mod phone_ddi {
    use super::*;
    use idevice::cryptexd::{self, Cryptex1Assets};
    use sha2::{Digest, Sha256};
    use std::sync::Mutex;

    // Reserve during discovery without authorizing unrelated connections.
    // Keep ownership after consumption until the Swift caller finishes.
    enum Consent { Reserved, Armed, Consumed }

    struct Request {
        token: u64,
        device: String,
        consent: Consent,
        stage: Stage,
        failures: std::collections::VecDeque<DownloadFailure>,
        reason: Option<String>,
    }

    static REQUEST: Mutex<Option<Request>> = Mutex::new(None);
    static STAGED_DIR: Mutex<Option<std::path::PathBuf>> = Mutex::new(None);

    /// Registers a pre-downloaded local directory containing verified Cryptex1 DDI files
    /// (fetched before starting the local loopback VPN, with HTTP Range resume).
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_set_ddi_dir(path: *const std::ffi::c_char) {
        let next = if path.is_null() {
            None
        } else {
            unsafe { std::ffi::CStr::from_ptr(path) }
                .to_str()
                .ok()
                .filter(|s| !s.is_empty())
                .map(std::path::PathBuf::from)
        };
        if let Ok(mut slot) = STAGED_DIR.lock() {
            *slot = next;
        }
    }

    fn load_staged_assets(dir: &std::path::Path) -> Option<Cryptex1Assets> {
        let mut parts = Vec::with_capacity(FILES.len());
        for file in FILES {
            let bytes = std::fs::read(dir.join(file.0)).ok()?;
            if !valid(&bytes, file) {
                return None;
            }
            parts.push(bytes);
        }
        let [manifest, trust, info, hash, image]: [Vec<u8>; 5] = parts.try_into().ok()?;
        let manifest: plist::Dictionary = plist::from_bytes(&manifest).ok()?;
        let identity = idevice::tss::select_cryptex_build_identity(&manifest).ok()?;
        Some(Cryptex1Assets::from_parts(image, trust, info, hash, identity.clone()))
    }

    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_prepare_ddi(device: *const std::ffi::c_char) -> u64 {
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(1);
        if device.is_null() { return 0; }
        // SAFETY: PhoneSetup supplies a borrowed NUL-terminated Swift string.
        let Ok(id) = unsafe { std::ffi::CStr::from_ptr(device) }.to_str() else { return 0 };
        let Ok(mut slot) = REQUEST.lock() else { return 0 };
        if id.is_empty() || slot.is_some() { return 0; }
        let token = NEXT.fetch_add(1, Ordering::Relaxed);
        if token == 0 { return 0; }
        if let Ok(mut probes) = PROBES.lock() { probes.clear(); }
        *slot = Some(Request { token, device: id.to_owned(), consent: Consent::Reserved, stage: Stage::Connecting, failures: Default::default(), reason: None });
        token
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_arm_ddi(token: u64) -> bool {
        let Ok(mut slot) = REQUEST.lock() else { return false };
        let Some(request) = slot.as_mut() else { return false };
        if request.token != token || !matches!(request.consent, Consent::Reserved) {
            return false;
        }
        request.consent = Consent::Armed;
        true
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_finish_ddi(token: u64) {
        if let Ok(mut slot) = REQUEST.lock() {
            if slot.as_ref().is_some_and(|r| r.token == token) {
                *slot = None;
            }
        }
    }

    impl Request {
        fn pending(&self, id: &str) -> bool {
            self.device == id && matches!(self.consent, Consent::Armed)
        }
    }

    pub(super) fn pending(id: &str) -> bool {
        REQUEST.lock().is_ok_and(|slot| slot.as_ref().is_some_and(|r| r.pending(id)))
    }

    // Stable ABI shared with PreparationStep in GlideReconnect.swift.
    #[derive(Clone, Copy, PartialEq, Debug)]
    #[repr(u8)]
    pub(super) enum Stage {
        Connecting = 0, Checking, Download, Verify, Identifiers, Signing, Transfer, Confirm, Controls,
    }

    #[unsafe(no_mangle)]
    pub extern "C" fn skyphone_ddi_stage(token: u64) -> u8 {
        REQUEST.lock().ok().and_then(|slot| slot.as_ref()
            .filter(|r| r.token == token).map(|r| r.stage as u8)).unwrap_or(0)
    }

    pub(super) fn report(token: u64, stage: Stage) {
        if let Ok(mut slot) = REQUEST.lock() {
            if let Some(request) = slot.as_mut().filter(|r| r.token == token) {
                request.stage = stage;
            }
        }
    }

    pub(super) fn take(id: &str) -> Option<u64> {
        let mut slot = REQUEST.lock().ok()?;
        let request = slot.as_mut().filter(|r| r.pending(id))?;
        request.consent = Consent::Consumed;
        request.stage = Stage::Checking;
        Some(request.token)
    }

    const ROOTS: [&str; 3] = [
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex",
        "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex",
        "https://fastly.jsdelivr.net/gh/doronz88/DeveloperDiskImage@69c05aa371c3b85178bd293eea030a4bfb40b847/PersonalizedImages/Xcode_iOS_DDI_Cryptex",
    ];
    const MIRROR_HOSTS: [&str; 3] = [
        "raw.githubusercontent.com",
        "cdn.jsdelivr.net",
        "fastly.jsdelivr.net",
    ];
    // Xcode 27C47. Never use an unpinned branch, executable mirror response
    // or server-provided path. No phone identifiers go to the mirror.
    const FILES: [(&str, usize, &str); 5] = [
        (
            "BuildManifest.plist",
            804097,
            "82dfaea6380c3c4e4c9f2d367b0f8524d3ccf3669ad5ce7d4a4f84b9daed61cb",
        ),
        (
            "Image.dmg.trustcache",
            1983,
            "d679b8aba65c3b38a0effb50c6e64865bcf83501bf614e212bd1343731b540ba",
        ),
        (
            "Image.dmg.cryptex_info",
            428,
            "d4cc2a0ac05e7df055e508a121188f046e0c811fb51df3196b47fa6d27631dfc",
        ),
        (
            "Image.dmg.root_hash",
            229,
            "757685da3dbc0d572682359ae9fb6ddcc53bf46f9af178359d55a03c6d40f500",
        ),
        (
            "Image.dmg",
            19717632,
            "e4b0de4bdf85edaacd01da60813e19aace08c727acb4ceb0e5309c7a3d2d8cea",
        ),
    ];

    fn valid(bytes: &[u8], file: (&str, usize, &str)) -> bool {
        bytes.len() == file.1 && format!("{:x}", Sha256::digest(bytes)) == file.2
    }

    #[derive(serde::Serialize)]
    struct DownloadFailure {
        file: &'static str,
        mirror: &'static str,
        attempt: u8,
        duration_ms: u64,
        error: String,
        http_status: Option<u16>,
    }

    fn record_failure(token: u64, failure: DownloadFailure) {
        if let Ok(mut slot) = REQUEST.lock() {
            if let Some(request) = slot.as_mut().filter(|r| r.token == token) {
                request.failures.push_back(failure);
            }
        }
    }

    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_ddi_failure(token: u64, out: *mut u8, capacity: usize) -> usize {
        if out.is_null() { return 0; }
        let Ok(mut slot) = REQUEST.lock() else { return 0 };
        let Some(request) = slot.as_mut().filter(|r| r.token == token) else { return 0 };
        let Some(event) = request.failures.front() else { return 0 };
        let Ok(bytes) = serde_json::to_vec(event) else { return 0 };
        if bytes.len() > capacity { return 0; }
        // SAFETY: caller supplies a writable buffer of capacity bytes for this call.
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), out, bytes.len()); }
        request.failures.pop_front();
        bytes.len()
    }

    /// Keeps why the preparation stopped, or clears it. `ddiReason` in PhoneController.swift reads it.
    /// Fixed words and numbers only: `<cause>` or `<cause>.<detail>`.
    fn explain(token: Option<u64>, reason: Option<String>) {
        if let (Some(token), Ok(mut slot)) = (token, REQUEST.lock()) {
            if let Some(request) = slot.as_mut().filter(|r| r.token == token) {
                request.reason = reason;
            }
        }
    }

    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_ddi_reason(token: u64, out: *mut u8, capacity: usize) -> usize {
        if out.is_null() { return 0; }
        let Ok(slot) = REQUEST.lock() else { return 0 };
        let Some(reason) = slot.as_ref().filter(|r| r.token == token).and_then(|r| r.reason.as_ref()) else { return 0 };
        if reason.len() > capacity { return 0; }
        // SAFETY: caller supplies a writable buffer of capacity bytes for this call.
        unsafe { std::ptr::copy_nonoverlapping(reason.as_ptr(), out, reason.len()); }
        reason.len()
    }

    // How long each question to iOS took in the last preparation. Fixed names and numbers only.
    static PROBES: Mutex<Vec<(&'static str, u64)>> = Mutex::new(Vec::new());

    /// Records the time of one question, also when a time limit drops it before the answer.
    struct Probe(&'static str, std::time::Instant);

    impl Drop for Probe {
        fn drop(&mut self) {
            if let Ok(mut probes) = PROBES.lock() {
                if probes.len() < 32 { probes.push((self.0, self.1.elapsed().as_millis() as u64)); }
            }
        }
    }

    pub(super) async fn timed<T>(name: &'static str, work: impl std::future::Future<Output = T>) -> T {
        let _probe = Probe(name, std::time::Instant::now());
        work.await
    }

    /// `<name>=<milliseconds>` pairs, separated by spaces.
    #[unsafe(no_mangle)]
    pub unsafe extern "C" fn skyphone_ddi_probes(out: *mut u8, capacity: usize) -> usize {
        if out.is_null() { return 0; }
        let Ok(probes) = PROBES.lock() else { return 0 };
        let mut text = String::new();
        for (name, time) in probes.iter() {
            let item = format!("{}{name}={time}", if text.is_empty() { "" } else { " " });
            if text.len() + item.len() > capacity { break; }
            text.push_str(&item);
        }
        // SAFETY: caller supplies a writable buffer of capacity bytes for this call.
        unsafe { std::ptr::copy_nonoverlapping(text.as_ptr(), out, text.len()); }
        text.len()
    }

    fn stage_of(token: u64) -> Stage {
        REQUEST.lock().ok().and_then(|slot| slot.as_ref()
            .filter(|r| r.token == token).map(|r| r.stage)).unwrap_or(Stage::Connecting)
    }

    /// The number that ends an iOS or Apple error text. The text itself is never kept.
    fn error_number(text: &str) -> Option<u32> {
        let text = text.trim_end_matches(')');
        let digits = text.len() - text.trim_end_matches(|c: char| c.is_ascii_digit()).len();
        text[text.len() - digits..].parse().ok()
    }

    /// Why one signing or installation try failed, and if a new try can help.
    fn install_failure(stage: Stage, error: IdeviceError) -> (String, bool) {
        let numbered = |cause: &str, text: &str| match error_number(text) {
            Some(number) => format!("{cause}.{number}"),
            None => cause.to_owned(),
        };
        match (stage, error) {
            (Stage::Signing, IdeviceError::UnexpectedResponse(text)) => (numbered("apple-refused", &text), false),
            (Stage::Signing, error) => (format!("apple-offline.{}", transport_error(error)), true),
            (Stage::Identifiers, IdeviceError::UnexpectedResponse(text)) => (numbered("no-identifiers", &text), false),
            (_, IdeviceError::UnexpectedResponse(text)) => match text.as_str() {
                "Mount inventory occupied" => ("restart.mounted".into(), false),
                "DDI registration changed" | "DDI registration remains" | "Ambiguous DDI inventory" =>
                    ("restart.registration".into(), false),
                // ENOSPC
                _ if error_number(&text) == Some(28) => ("no-space".into(), false),
                _ => (numbered("install-refused", &text), false),
            },
            (_, IdeviceError::ImageNotMounted) => ("not-installed".into(), true),
            (_, error) => (format!("link-lost.{}", transport_error(error)), true),
        }
    }

    // Never forward response text, arbitrary headers, URLs or device details.
    fn transport_error(error: idevice::IdeviceError) -> String {
        use idevice::IdeviceError;
        match error {
            IdeviceError::Socket(e) => {
                if e.kind() == std::io::ErrorKind::TimedOut { return "timeout".into(); }
                if let Some(code) = e.raw_os_error() { return format!("io_{:?}_os_{code}", e.kind()); }
                let detail = e.to_string();
                let reason = if detail.contains("failed to lookup address") { "dns" }
                    else if detail.contains("certificate") { "tls_certificate" }
                    else if detail.contains("TLS") || detail.contains("peer sent") { "tls" }
                    else { "io" };
                format!("{reason}_{:?}", e.kind())
            }
            IdeviceError::Rustls(_) => "tls".into(),
            IdeviceError::Http(message) => match message.as_str() {
                "unexpected redirect" | "connection closed before HTTP headers were complete"
                | "connection closed before HTTP body was complete" | "malformed chunked HTTP body"
                | "invalid or conflicting HTTP Content-Length header" | "empty HTTP response"
                | "non-UTF-8 HTTP header block" | "HTTP Content-Length exceeds addressable memory" => message.replace(' ', "_"),
                _ if message.starts_with("TSS request failed with HTTP status ") =>
                    error_number(&message).map_or("http".into(), |status| format!("http_{status}")),
                _ => "malformed_http_response".into(),
            },
            _ => "transport".into(),
        }
    }

    async fn download(root: &str, index: usize) -> Result<Vec<u8>, (Stage, String, Option<u16>)> {
        let file = FILES[index];
        let response = idevice::http::HttpRequest::get(format!("{root}/{}", file.0))
            .https_only().send().await.map_err(|e| (Stage::Download, transport_error(e), None))?;
        if response.status != 200 { return Err((Stage::Download, "http".into(), Some(response.status))); }
        if !valid(&response.body, file) {
            let reason = if response.body.len() != file.1 { "size_mismatch" } else { "sha256_mismatch" };
            return Err((Stage::Verify, reason.into(), Some(200)));
        }
        Ok(response.body)
    }

    // Three mirrors can take up to 279s combined. Reserve another 61s for
    // device checks, personalization, transfer and confirmation.
    pub(super) const PREPARATION_TIMEOUT: Duration = Duration::from_secs(340);

    fn download_timeout(file: &str) -> Duration {
        Duration::from_secs(match file {
            "BuildManifest.plist" => 15,
            "Image.dmg" => 60,
            _ => 6,
        })
    }

    async fn assets(token: u64, roots: [&str; 3]) -> Result<Cryptex1Assets, PublicFailure> {
        // Prefer pre-VPN staged local files if Swift already downloaded & verified them.
        if let Some(dir) = STAGED_DIR.lock().ok().and_then(|s| s.clone()) {
            report(token, Stage::Verify);
            if let Some(bundle) = load_staged_assets(&dir) {
                return Ok(bundle);
            }
        }
        let mut preferred = 0usize;
        let mut parts = Vec::new();
        for index in 0..FILES.len() {
            report(token, Stage::Download);
            // Switch mirrors on failure and keep the working one for subsequent files.
            let timeout = download_timeout(FILES[index].0);
            let mut failure = Stage::Download;
            let mut part = None;
            for attempt in 1..=(roots.len() as u8) {
                let started = std::time::Instant::now();
                let (stage, error, http_status) = match tokio::time::timeout(timeout, download(roots[preferred], index)).await {
                    Ok(Ok(bytes)) => { part = Some(bytes); break; }
                    Ok(Err(reason)) => reason,
                    Err(_) => (Stage::Download, "timeout".into(), None),
                };
                if matches!(stage, Stage::Verify) { failure = Stage::Verify; }
                record_failure(token, DownloadFailure {
                    file: FILES[index].0,
                    mirror: MIRROR_HOSTS[preferred % MIRROR_HOSTS.len()],
                    attempt, duration_ms: started.elapsed().as_millis() as u64, error: error.clone(), http_status,
                });
                explain(Some(token), Some(format!("download.{error}")));
                preferred = (preferred + 1) % roots.len();
            }
            parts.push(part.ok_or_else(|| {
                report(token, failure);
                developer_image_unavailable()
            })?);
        }
        report(token, Stage::Verify);
        explain(Some(token), None);
        let [manifest, trust, info, hash, image]: [Vec<u8>; 5] = parts.try_into()
            .map_err(|_| developer_image_incompatible())?;
        let manifest: plist::Dictionary =
            plist::from_bytes(&manifest).map_err(|_| developer_image_incompatible())?;
        let identity = idevice::tss::select_cryptex_build_identity(&manifest)
            .map_err(|_| developer_image_incompatible())?;
        Ok(Cryptex1Assets::from_parts(image, trust, info, hash, identity.clone()))
    }

    async fn inventory(
        provider: &mut impl RsdProvider,
        handshake: &mut RsdHandshake,
    ) -> Result<Option<cryptexd::InstalledCryptex>, PublicFailure> {
        let installed = tokio::time::timeout(
            DEVELOPER_READINESS_TIMEOUT,
            timed("inventory", cryptexd::installed_ddi(provider, handshake)),
        )
        .await
        .map_err(|_| developer_image_connection_failed())?
        .map_err(|_| developer_image_connection_failed())?;
        Ok(installed)
    }

    // A partially available control stack is never a reason to remove an image.
    fn has_registered_controls(
        before: Option<&cryptexd::InstalledCryptex>,
        handshake: &RsdHandshake,
    ) -> bool {
        before.is_some() && [SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE]
            .iter().any(|name| handshake.services.contains_key(*name))
    }

    pub(super) async fn prepare(
        provider: &mut impl RsdProvider,
        handshake: &mut RsdHandshake,
        token: Option<u64>,
    ) -> Result<DeveloperReady, PublicFailure> {
        let unsupported = || {
            explain(token, Some("unsupported".into()));
            developer_image_incompatible()
        };
        let service = handshake
            .services
            .get("com.apple.security.cryptexd.remote")
            .ok_or_else(unsupported)?;
        let supported = service.features.as_ref().is_some_and(|features| {
            [
                cryptexd::FEATURE_CRYPTEX_INSTALL,
                cryptexd::FEATURE_READ_IDENTIFIERS,
            ]
            .iter()
            .all(|key| features.iter().any(|v| v == key))
        });
        let inventory_lost = |failure| {
            explain(token, Some("link-lost.inventory".into()));
            failure
        };
        let before = inventory(provider, handshake).await.map_err(inventory_lost)?;
        if has_registered_controls(before.as_ref(), handshake) {
            return Ok(DeveloperReady);
        }
        // Installed and mounted are independent after a manual unmount.
        // Require a successful, empty mount inventory before offering repair.
        if let Err(error) = timed("mounts", cryptexd::require_empty_mounts(provider, handshake)).await {
            let (reason, _) = install_failure(Stage::Checking, error);
            let mounted = reason == "restart.mounted";
            explain(token, Some(reason));
            // The image is there, but its controls did not start. In a preparation, the caller now waits
            // for them. If they do not start, only a restart of the iPhone clears the mounted image.
            if mounted && before.is_some() && token.is_some() { return Ok(DeveloperReady); }
            return Err(developer_image_incompatible());
        }
        if !supported {
            return Err(unsupported());
        }
        let token = token.ok_or_else(developer_image_unavailable)?;
        let bundle = assets(token, ROOTS).await?;
        report(token, Stage::Checking);
        let progress = |stage| {
            use cryptexd::InstallStage;
            report(token, match stage {
                InstallStage::Identifiers => Stage::Identifiers,
                InstallStage::Signing => Stage::Signing,
                InstallStage::Transfer => Stage::Transfer,
                InstallStage::Confirm => Stage::Confirm,
            });
        };
        let mut current = inventory(provider, handshake).await.map_err(inventory_lost)?;
        if before != current {
            explain(Some(token), Some("link-lost.changed".into()));
            return Err(developer_image_incompatible());
        }
        for attempt in 1..=INSTALL_ATTEMPTS {
            let error = match timed("install", cryptexd::install_ddi(provider, handshake, &bundle, current.as_ref(), progress)).await {
                Ok(_) => break,
                Err(error) => error,
            };
            let (reason, retry) = install_failure(stage_of(token), error);
            explain(Some(token), Some(reason));
            if !retry || attempt == INSTALL_ATTEMPTS { return Err(developer_image_unavailable()); }
            tokio::time::sleep(Duration::from_millis(1500 * attempt)).await;
            // A dropped transfer may have committed, and a failed repair may have removed the old
            // registration. Only a new, successful inventory decides what the next try does.
            current = inventory(provider, handshake).await.map_err(inventory_lost)?;
            if current.is_none() { continue; }
            // Only a mounted image proves that an earlier registration was replaced. A silent iPhone does not.
            let mounts = timed("mounts", cryptexd::require_empty_mounts(provider, handshake));
            if before.is_none() || mounts.await.is_err_and(|error| {
                install_failure(Stage::Checking, error).0 == "restart.mounted"
            }) { break; }
        }
        explain(Some(token), None);
        Ok(DeveloperReady)
    }

    const INSTALL_ATTEMPTS: u64 = 3;

    #[cfg(test)]
    mod tests {
        use super::*;
        static TEST_OWNER: Mutex<()> = Mutex::new(());
        #[test]
        fn registration_without_services_still_needs_a_mount_check() {
            let image = cryptexd::InstalledCryptex {
                identifier: "com.apple.MobileAsset.DDI".into(), version: "1".into(),
            };
            let mut peer = RsdHandshake {
                services: Default::default(), protocol_version: 1,
                properties: Default::default(), uuid: String::new(),
            };
            assert!(!has_registered_controls(Some(&image), &peer));
            for name in [SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE] {
                peer.services.clear();
                peer.services.insert(name.into(), idevice::rsd::RsdService {
                    entitlement: String::new(), port: 1, uses_remote_xpc: true,
                    features: None, service_version: None,
                });
                assert!(has_registered_controls(Some(&image), &peer));
            }
        }

        #[test]
        fn missing_image_requires_an_unambiguous_inventory() {
            use plist::{Dictionary, Value};
            assert!(cryptexd::parse_inventory(None).is_err());
            let mut reply = Dictionary::new();
            assert!(cryptexd::parse_inventory(Some(&Value::Dictionary(reply.clone()))).is_err());
            let mut check = |entries| {
                reply.insert("remote-cryptex-array".into(), Value::Array(entries));
                cryptexd::parse_inventory(Some(&Value::Dictionary(reply.clone())))
            };
            assert!(check(vec![]).unwrap().is_empty());
            assert!(check(vec![Value::Dictionary(Dictionary::new())]).is_err());
            let mut entry = Dictionary::new();
            entry.insert("remote-cryptex-identifier".into(), Value::String(String::new()));
            assert!(check(vec![Value::Dictionary(entry.clone())]).is_err());
            entry.insert("remote-cryptex-identifier".into(), Value::String("com.apple.MobileAsset.DDI".into()));
            let image = Value::Dictionary(entry);
            assert!(check(vec![image.clone(), Value::Boolean(false)]).is_err());
            assert_eq!(check(vec![image]).unwrap()[0].identifier, "com.apple.MobileAsset.DDI");
        }

        #[test]
        fn transfer_uses_partial_window_before_waiting_for_credit() {
            use tokio::io::{AsyncReadExt, AsyncWriteExt};
            let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            rt.block_on(async {
                let (socket, mut peer) = tokio::io::duplex(8192);
                let mut client = idevice::RemoteXpcClient::new(socket).await.unwrap();
                let receiver = tokio::spawn(async move {
                    let mut magic = [0; 24];
                    peer.read_exact(&mut magic).await.unwrap();
                    let mut received = Vec::new();
                    let mut limit = 65535;
                    loop {
                        let mut header = [0; 9];
                        peer.read_exact(&mut header).await.unwrap();
                        let size = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
                        let mut bytes = vec![0; size];
                        peer.read_exact(&mut bytes).await.unwrap();
                        if header[3] != 0 { continue; }
                        assert!(size <= 16384);
                        received.extend(bytes);
                        assert!(received.len() <= limit);
                        if header[4] & 1 != 0 { return received; }
                        // Grant credit only after the previous window is consumed.
                        if received.len() == limit {
                            for stream in [0, 5] {
                                peer.write_all(&[0,0,4,8,0,0,0,0,stream,0,0,16,0]).await.unwrap();
                            }
                            limit += 4096;
                        }
                    }
                });
                let data = vec![0x5a; 100_000];
                tokio::time::timeout(Duration::from_secs(2), async {
                    client.send_file_transfer(1, &data).await.unwrap();
                    let received = receiver.await.unwrap();
                    assert_eq!(&received[24..], data.as_slice());
                }).await.expect("file transfer stalled waiting for full-size credit");
            });
        }
        #[test]
        fn exclusive_consent_cancellation_and_single_use() {
            let _guard = TEST_OWNER.lock().unwrap();
            let reserve = || unsafe { skyphone_prepare_ddi(c"phone".as_ptr()) };
            let first = reserve();
            assert_ne!(first, 0);
            assert!(!pending("phone") && take("phone").is_none());
            assert_eq!(reserve(), 0);
            assert!(!skyphone_arm_ddi(0));
            assert!(skyphone_arm_ddi(first));
            let rejected = unsafe { skyphone_prepare_ddi(c"other".as_ptr()) };
            assert_eq!(rejected, 0);
            skyphone_finish_ddi(rejected);
            assert!(!pending("other") && take("other").is_none());
            assert!(pending("phone"));
            skyphone_finish_ddi(first);
            assert!(take("phone").is_none());

            let next = reserve();
            assert_ne!(next, first);
            assert!(skyphone_arm_ddi(next));
            skyphone_finish_ddi(first); // delayed cancellation of a previous attempt
            assert_eq!(take("phone"), Some(next));
            let event = |attempt| DownloadFailure {
                file: FILES[0].0, mirror: "raw.githubusercontent.com", attempt,
                duration_ms: 6012, error: "http".into(), http_status: Some(429),
            };
            record_failure(first, event(3));
            record_failure(next, event(1));
            record_failure(next, event(2));
            let read = |token, capacity| {
                let mut buf = [0; 512];
                let len = unsafe { skyphone_ddi_failure(token, buf.as_mut_ptr(), capacity) };
                serde_json::from_slice::<serde_json::Value>(&buf[..len]).ok()
            };
            assert!(read(first, 512).is_none());
            assert!(read(next, 1).is_none());
            assert_eq!(read(next, 512).unwrap(), serde_json::json!({
                "file":"BuildManifest.plist", "mirror":"raw.githubusercontent.com",
                "attempt":1, "duration_ms":6012, "error":"http", "http_status":429
            }));
            assert_eq!(read(next, 512).unwrap()["attempt"], 2);
            assert!(read(next, 512).is_none());
            let reason = |token, capacity| {
                let mut buf = [0; 64];
                let len = unsafe { skyphone_ddi_reason(token, buf.as_mut_ptr(), capacity) };
                String::from_utf8(buf[..len].to_vec()).unwrap()
            };
            assert_eq!(reason(next, 64), "");
            explain(Some(next), Some("no-space".into()));
            explain(Some(first), Some("restart".into()));
            explain(None, None);
            assert_eq!((reason(next, 64).as_str(), reason(first, 64).as_str(), reason(next, 3).as_str()), ("no-space", "", ""));
            explain(Some(next), None);
            assert_eq!(reason(next, 64), "");
            report(next, Stage::Signing);
            report(first, Stage::Transfer);
            assert_eq!(skyphone_ddi_stage(next), 5);
            assert_eq!(skyphone_ddi_stage(first), 0);
            assert!(take("phone").is_none() && !skyphone_arm_ddi(next));
            assert_eq!(reserve(), 0);
            skyphone_finish_ddi(next);
            let cancelled = reserve();
            assert_ne!(cancelled, 0);
            skyphone_finish_ddi(cancelled);
            assert!(!skyphone_arm_ddi(cancelled));
        }
        #[test]
        fn transport_diagnostics_do_not_forward_untrusted_text() {
            let failure = idevice::IdeviceError::Http("malformed HTTP status line: private".into());
            assert_eq!(transport_error(failure), "malformed_http_response");
            let socket = std::io::Error::from_raw_os_error(61);
            assert!(transport_error(socket.into()).ends_with("_os_61"));
        }
        #[test]
        fn each_failure_has_a_fixed_reason_without_the_error_text() {
            let text = |t: &str| IdeviceError::UnexpectedResponse(t.into());
            let refused = "it's a phone (name: 37)";
            for (stage, error, reason, retry) in [
                (Stage::Signing, text("TSS declined the request with status 94"), "apple-refused.94", false),
                (Stage::Signing, text("TSS response contains a malformed plist"), "apple-refused", false),
                (Stage::Signing, IdeviceError::Http("TSS request failed with HTTP status 503".into()), "apple-offline.http_503", true),
                (Stage::Signing, std::io::Error::from(std::io::ErrorKind::TimedOut).into(), "apple-offline.timeout", true),
                (Stage::Identifiers, text("cryptexd routine `get-nonce` failed: EPERM (1)"), "no-identifiers.1", false),
                (Stage::Transfer, text("cryptexd routine `install` failed: ENOSPC (28)"), "no-space", false),
                (Stage::Transfer, text(refused), "install-refused.37", false),
                (Stage::Transfer, text("Mount inventory occupied"), "restart.mounted", false),
                (Stage::Confirm, IdeviceError::ImageNotMounted, "not-installed", true),
                (Stage::Checking, std::io::Error::from(std::io::ErrorKind::TimedOut).into(), "link-lost.timeout", true),
            ] {
                assert_eq!(install_failure(stage, error), (reason.to_owned(), retry));
            }
        }
        #[test]
        fn preparation_budget_covers_both_mirrors_and_installation() {
            let seconds = FILES.map(|file| download_timeout(file.0).as_secs());
            assert_eq!(seconds, [15, 6, 6, 6, 60]);
            let worst_case = ROOTS.len() as u64 * seconds.iter().sum::<u64>();
            assert!(PREPARATION_TIMEOUT.as_secs() >= worst_case + 54);
        }
        #[test]
        fn rejects_corrupt_or_short_downloads() {
            let file = (
                "test",
                3,
                "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
            );
            assert!(valid(b"abc", file));
            assert!(!valid(b"abd", file));
            assert!(!valid(b"ab", file));
        }
        #[test]
        #[ignore = "downloads the pinned DDI, no device or personalization"]
        fn download_and_parse() {
            let _guard = TEST_OWNER.lock().unwrap();
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let token = unsafe { skyphone_prepare_ddi(c"test".as_ptr()) };
            assert_ne!(token, 0);
            let bundle = rt.block_on(assets(token, ROOTS)).unwrap();
            let mut buf = [0; 512];
            let mut pop = || unsafe { skyphone_ddi_failure(token, buf.as_mut_ptr(), buf.len()) };
            assert_eq!(pop(), 0, "primary mirror needed fallback");
            let alternate = rt.block_on(assets(token, ["https://127.0.0.1:1", ROOTS[1], ROOTS[2]])).unwrap();
            let len = pop();
            assert_eq!(pop(), 0);
            skyphone_finish_ddi(token);
            let event: serde_json::Value = serde_json::from_slice(&buf[..len]).unwrap();
            assert_eq!(event["file"], "BuildManifest.plist");
            assert_eq!(event["attempt"], 1);
            assert!(event["duration_ms"].is_number());
            assert!(event["error"].as_str().unwrap().contains("ConnectionRefused"));
            alternate.nonce_domain().unwrap();
            alternate.cryptex1_properties().unwrap();
            bundle.nonce_domain().unwrap();
            bundle.cryptex1_properties().unwrap();
        }
    }
}
