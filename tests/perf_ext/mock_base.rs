//! Minimal mock `base` crate matching RustDesk's `base::message_proto` types
//! so `tests/perf_ext/standalone_tests.rs` compiles and tests the REAL production
//! `overlay/rust/perf_ext/*.rs` files verbatim.

pub mod message_proto {
    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct MouseEvent {
        pub mask: i32,
        pub x: i32,
        pub y: i32,
        pub modifiers: Vec<i32>,
    }

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct KeyEvent {
        pub id: i32,
    }

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct CursorPosition {
        pub x: i32,
        pub y: i32,
    }

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct Clipboard {
        pub id: i32,
    }

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct MultiClipboards;
    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct Cliprdr;
    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct FileAction;
    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct FileResponse;
    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct AudioFrame {
        pub seq: i32,
    }

    pub mod message {
        use super::*;

        #[derive(Clone, Debug, PartialEq, Eq)]
        pub enum Union {
            MouseEvent(MouseEvent),
            KeyEvent(KeyEvent),
            CursorPosition(CursorPosition),
            Clipboard(Clipboard),
            MultiClipboards(MultiClipboards),
            Cliprdr(Cliprdr),
            FileAction(FileAction),
            FileResponse(FileResponse),
            AudioFrame(AudioFrame),
        }
    }

    #[derive(Clone, Debug, Default, PartialEq, Eq)]
    pub struct Message {
        pub union: Option<message::Union>,
    }
}
