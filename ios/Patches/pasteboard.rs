// Clipboard writes through CoreDevice's pasteboard service.
//
// PhoneDive is in the background while it controls another app, and iOS ignores UIPasteboard writes
// from a background app. Text that the hardware keyboard layout cannot type (Arabic on a US layout,
// emoji) is pasted, so it needs a clipboard write that also works from the background.
mod pasteboard {
    use std::collections::VecDeque;
    use std::ffi::CStr;
    use std::os::raw::c_char;
    use std::sync::Mutex;
    use std::time::Duration;

    use idevice::core_device::{DataInclusionPolicy, GENERAL_PASTEBOARD, PasteboardServiceClient};
    use tokio::sync::Notify;
    use tokio::time::timeout;

    type ClipCallback = extern "C" fn(u64, bool);
    type Client = PasteboardServiceClient<Box<dyn idevice::ReadWrite>>;

    /// Swift keeps one table of callbacks for this worker and `fast_input`, so the IDs must not overlap.
    const FIRST_ID: u64 = 1 << 62;
    const MAX_TEXT_BYTES: usize = 16 * 1024;
    /// A copied photo stays a promise, so saving the old clipboard is fast.
    const INLINE_LIMIT: i64 = 64 * 1024;

    static WAKE: Notify = Notify::const_new();
    static STATE: Mutex<State> = Mutex::new(State {
        available: false,
        next_id: FIRST_ID,
        queue: VecDeque::new(),
    });

    struct State {
        available: bool,
        next_id: u64,
        queue: VecDeque<Op>,
    }

    enum Kind {
        Set(String),
        Restore,
    }

    struct Op {
        id: u64,
        kind: Kind,
        callback: Option<ClipCallback>,
    }

    impl Op {
        fn finish(mut self, ok: bool) {
            if let Some(cb) = self.callback.take() { cb(self.id, ok); }
        }
    }

    impl Drop for Op {
        fn drop(&mut self) {
            if let Some(cb) = self.callback.take() { cb(self.id, false); }
        }
    }

    fn with_state<R>(f: impl FnOnce(&mut State) -> R) -> R {
        f(&mut STATE.lock().unwrap_or_else(|e| e.into_inner()))
    }

    struct Owner;
    impl Owner {
        fn register() -> Option<Self> {
            with_state(|s| {
                if s.available { return None; }
                s.available = true;
                Some(Self)
            })
        }
    }
    impl Drop for Owner {
        fn drop(&mut self) {
            // The callbacks run after the lock is free.
            let dropped: Vec<Op> = with_state(|s| {
                s.available = false;
                s.queue.drain(..).collect()
            });
            drop(dropped);
        }
    }

    fn push(kind: Kind, callback: Option<ClipCallback>) -> u64 {
        let id = with_state(|s| {
            if !s.available { return 0; }
            let id = s.next_id;
            s.next_id = s.next_id.wrapping_add(1).max(FIRST_ID);
            s.queue.push_back(Op { id, kind, callback });
            id
        });
        if id != 0 { WAKE.notify_one(); }
        id
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn phonedive_clip_available() -> bool {
        with_state(|s| s.available)
    }

    /// Replaces the clipboard text and keeps the old text for `phonedive_clip_restore`.
    /// Returns zero, without a callback, when the text or the service is not usable.
    #[unsafe(no_mangle)]
    pub extern "C" fn phonedive_clip_set(text_ptr: *const c_char, callback: ClipCallback) -> u64 {
        if text_ptr.is_null() { return 0; }
        let Ok(text) = unsafe { CStr::from_ptr(text_ptr) }.to_str() else { return 0 };
        if text.is_empty() || text.len() > MAX_TEXT_BYTES { return 0; }
        push(Kind::Set(text.to_string()), Some(callback))
    }

    /// Puts the old text back, but only while the clipboard still holds the text that PhoneDive wrote.
    #[unsafe(no_mangle)]
    pub extern "C" fn phonedive_clip_restore() {
        push(Kind::Restore, None);
    }

    /// The text to keep for the restore. A second write before the restore keeps the first saved text.
    fn text_to_save(current: Option<String>, written: Option<&str>, saved: Option<String>) -> Option<String> {
        if current.is_some() && current.as_deref() == written { saved } else { current }
    }

    async fn read_text(client: &mut Client) -> Option<Option<String>> {
        let read = client.get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::Threshold(INLINE_LIMIT));
        timeout(Duration::from_millis(700), read).await.ok()?.ok().map(|s| s.text())
    }

    async fn write_text(client: &mut Client, text: &str) -> bool {
        matches!(
            timeout(Duration::from_millis(1000), client.set_text(text, GENERAL_PASTEBOARD)).await,
            Ok(Ok(()))
        )
    }

    pub(super) async fn serve(
        mut adapter: super::tcp::handle::AdapterHandle,
        mut handshake: super::RsdHandshake,
    ) {
        use idevice::RsdService;
        if !handshake.services.contains_key(Client::rsd_service_name().as_ref()) {
            return std::future::pending().await;
        }
        let Some(_owner) = Owner::register() else { return std::future::pending().await };
        let mut client: Option<Client> = None;
        let mut saved: Option<String> = None;
        let mut written: Option<String> = None;

        loop {
            let Some(op) = with_state(|s| s.queue.pop_front()) else {
                WAKE.notified().await;
                continue;
            };
            if client.is_none() {
                client = timeout(
                    Duration::from_millis(1000),
                    Client::connect_rsd(&mut adapter, &mut handshake),
                )
                .await
                .ok()
                .and_then(Result::ok);
            }
            let Some(active) = client.as_mut() else {
                op.finish(false);
                continue;
            };
            let current = read_text(active).await;
            // After a timeout, the next reply on this connection can belong to the old request.
            let Some(current) = current else {
                client = None;
                op.finish(false);
                continue;
            };
            let ok = match &op.kind {
                Kind::Set(text) => {
                    saved = text_to_save(current, written.as_deref(), saved.take());
                    let ok = write_text(active, text).await;
                    if ok { written = Some(text.clone()); }
                    ok
                }
                Kind::Restore => {
                    let ours = written.is_some() && current == written;
                    written = None;
                    match saved.take() {
                        Some(old) if ours => write_text(active, &old).await,
                        _ => true,
                    }
                }
            };
            if !ok { client = None; }
            op.finish(ok);
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn a_second_write_keeps_the_clipboard_of_the_user() {
            let own = Some("copied by the user".to_string());
            let first = text_to_save(own.clone(), None, None);
            assert_eq!(first, own);
            // The clipboard still holds our first text, so the saved text must survive.
            assert_eq!(text_to_save(Some("مرحبا".into()), Some("مرحبا"), first), own);
            // The user copied something new after our write.
            assert_eq!(
                text_to_save(Some("new".into()), Some("مرحبا"), own),
                Some("new".to_string())
            );
            // An empty clipboard has nothing to restore.
            assert_eq!(text_to_save(None, None, None), None);
        }

        #[test]
        fn requests_without_a_session_are_refused() {
            extern "C" fn cb(_: u64, _: bool) {}
            let text = std::ffi::CString::new("المستشفى").unwrap();
            assert_eq!(phonedive_clip_set(text.as_ptr(), cb), 0);
            assert_eq!(phonedive_clip_set(std::ptr::null(), cb), 0);
        }
    }
}
