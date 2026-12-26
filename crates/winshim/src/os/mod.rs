//! `std::os::windows` where it exists, look-alikes elsewhere.

#[cfg(windows)]
pub use std::os::windows;

#[cfg(not(windows))]
pub mod windows {
    pub use super::windows_process as process;

    pub mod ffi {
        use std::ffi::{OsStr, OsString};

        /// `encode_wide`: UTF-16 of the string (lossy for non-UTF-8 bytes).
        pub trait OsStrExt {
            fn encode_wide(&self) -> std::vec::IntoIter<u16>;
        }
        impl OsStrExt for OsStr {
            fn encode_wide(&self) -> std::vec::IntoIter<u16> {
                self.to_string_lossy().encode_utf16().collect::<Vec<u16>>().into_iter()
            }
        }

        /// `from_wide`: a string from UTF-16 (lossy for unpaired surrogates).
        pub trait OsStringExt {
            fn from_wide(wide: &[u16]) -> Self;
        }
        impl OsStringExt for OsString {
            fn from_wide(wide: &[u16]) -> OsString {
                OsString::from(String::from_utf16_lossy(wide))
            }
        }
    }

    pub mod fs {
        use std::fs::File;
        use std::io;
        use std::os::unix::fs::FileExt as _;

        /// `seek_read` / `seek_write` as positioned reads and writes (the file's cursor is not
        /// moved, unlike Windows; no caller here relies on it).
        pub trait FileExt {
            fn seek_read(&self, buf: &mut [u8], offset: u64) -> io::Result<usize>;
            fn seek_write(&self, buf: &[u8], offset: u64) -> io::Result<usize>;
        }
        impl FileExt for File {
            fn seek_read(&self, buf: &mut [u8], offset: u64) -> io::Result<usize> {
                self.read_at(buf, offset)
            }
            fn seek_write(&self, buf: &[u8], offset: u64) -> io::Result<usize> {
                self.write_at(buf, offset)
            }
        }

        /// `OpenOptionsExt`: Windows' share and attribute flags have no meaning here (accepted,
        /// ignored).
        pub trait OpenOptionsExt {
            fn share_mode(&mut self, _: u32) -> &mut Self;
            fn custom_flags(&mut self, _: u32) -> &mut Self;
            fn attributes(&mut self, _: u32) -> &mut Self;
            fn access_mode(&mut self, _: u32) -> &mut Self;
        }
        impl OpenOptionsExt for std::fs::OpenOptions {
            fn share_mode(&mut self, _: u32) -> &mut Self {
                self
            }
            fn custom_flags(&mut self, _: u32) -> &mut Self {
                self
            }
            fn attributes(&mut self, _: u32) -> &mut Self {
                self
            }
            fn access_mode(&mut self, _: u32) -> &mut Self {
                self
            }
        }
    }
}

#[cfg(not(windows))]
pub mod windows_process {
    /// `CommandExt::creation_flags`: no meaning here (accepted, ignored).
    pub trait CommandExt {
        fn creation_flags(&mut self, _: u32) -> &mut std::process::Command;
    }
    impl CommandExt for std::process::Command {
        fn creation_flags(&mut self, _: u32) -> &mut std::process::Command {
            self
        }
    }
}
