// Keep untrusted errors and peer data inside the native boundary.
use super::{IdeviceError, PublicFailure, RemotePairingError};
use std::sync::Mutex;

/// Why the last pairing attempt failed, as `<cause>.<stage>` from our own fixed words. Empty when none failed.
static REASON: Mutex<String> = Mutex::new(String::new());

pub(super) async fn recorded(
    attempt: impl std::future::Future<Output = Result<(), PublicFailure>>,
) -> Result<(), PublicFailure> {
    explain(None);
    let result = attempt.await;
    explain(result.as_ref().err());
    result
}

fn explain(failure: Option<&PublicFailure>) {
    let short = |word: &'static str| word.strip_prefix("pair_setup_").unwrap_or(word);
    if let Ok(mut reason) = REASON.lock() {
        *reason = failure.map_or_else(String::new, |f| format!("{}.{}", short(f.code), short(f.stage)));
    }
}

/// # Safety
/// `out` must be writable for `capacity` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn phonedive_pair_reason(out: *mut u8, capacity: usize) -> usize {
    let Ok(reason) = REASON.lock() else { return 0 };
    if out.is_null() || reason.len() > capacity {
        return 0;
    }
    // SAFETY: the caller supplies a writable buffer of `capacity` bytes for this call.
    unsafe { std::ptr::copy_nonoverlapping(reason.as_ptr(), out, reason.len()) };
    reason.len()
}

pub(super) fn failure(error: Option<IdeviceError>, stage: &'static str) -> PublicFailure {
    use IdeviceError as E;
    use RemotePairingError as R;
    let code = match error {
        None | Some(E::Timeout) => "pair_setup_timeout",
        Some(E::Socket(e)) => match e.kind() {
            std::io::ErrorKind::TimedOut => "pair_setup_timeout",
            std::io::ErrorKind::UnexpectedEof
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::ConnectionAborted
            | std::io::ErrorKind::BrokenPipe => "pair_setup_closed",
            _ => "pair_setup_socket",
        },
        Some(E::RemotePairing(R::SrpAuthFailed | R::PeerAuthenticationFailed)) => "pair_setup_auth",
        Some(E::RemotePairing(R::PairingRejected(_))) => "pair_setup_peer",
        Some(E::RemotePairing(R::PairRecordPersistenceFailed)) => "pair_setup_storage",
        Some(
            E::UnexpectedResponse(_)
            | E::RemotePairing(R::MalformedTlv | R::UnknownTlv(_) | R::PeerIdentityMalformed(_)),
        ) => "pair_setup_response",
        _ => "pair_setup_failed",
    };
    PublicFailure::new(
        code,
        stage,
        false,
        "The authenticated Pair Setup exchange failed.",
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_last_attempt_is_explained_without_payloads() {
        let read = |capacity| {
            let mut buf = [0; 64];
            let len = unsafe { phonedive_pair_reason(buf.as_mut_ptr(), capacity) };
            String::from_utf8(buf[..len].to_vec()).unwrap()
        };
        let run = |result| {
            tokio::runtime::Builder::new_current_thread().build().unwrap().block_on(recorded(async { result }))
        };
        let refused = failure(Some(IdeviceError::UnexpectedResponse("private".into())), "pair_setup_known");
        assert!(run(Err(refused)).is_err());
        assert_eq!((read(64).as_str(), read(3).as_str()), ("response.known", ""));
        assert!(run(Err(failure(None, "pair_setup"))).is_err());
        assert_eq!(read(64), "timeout.pair_setup");
        assert!(run(Ok(())).is_ok());
        assert_eq!(read(64), "");
    }

    #[test]
    fn setup_categories_do_not_forward_payloads() {
        use std::io::{Error, ErrorKind};
        for (error, expected) in [
            (None, "timeout"),
            (Some(IdeviceError::Timeout), "timeout"),
            (
                Some(IdeviceError::Socket(Error::from(ErrorKind::UnexpectedEof))),
                "closed",
            ),
            (
                Some(IdeviceError::Socket(Error::from(ErrorKind::Other))),
                "socket",
            ),
            (
                Some(IdeviceError::UnexpectedResponse("private".into())),
                "response",
            ),
            (Some(RemotePairingError::SrpAuthFailed.into()), "auth"),
            (
                Some(RemotePairingError::PairingRejected("private".into()).into()),
                "peer",
            ),
            (
                Some(RemotePairingError::PairRecordPersistenceFailed.into()),
                "storage",
            ),
            (Some(RemotePairingError::PairVerifyFailed.into()), "failed"),
        ] {
            let f = failure(error, "pair_setup_sent");
            assert_eq!(f.code, format!("pair_setup_{expected}"));
            assert_eq!(f.stage, "pair_setup_sent");
            assert!(!f.message.contains("private"));
        }
    }
}
