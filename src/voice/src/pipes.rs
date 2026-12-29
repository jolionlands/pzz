//! Windows launches use private, non-inherited handles. Verify both pipe
//! servers against the process that launched us before touching a microphone.

use crate::{Error, Result};
use std::{
    fs::File,
    os::windows::{fs::OpenOptionsExt, io::AsRawHandle},
    sync::{Mutex, MutexGuard, OnceLock},
};
use windows::{
    Win32::{
        Foundation::HANDLE,
        Storage::FileSystem::{FlushFileBuffers, SECURITY_ANONYMOUS, SECURITY_SQOS_PRESENT},
        System::{
            Diagnostics::ToolHelp::{
                CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW,
                TH32CS_SNAPPROCESS,
            },
            Pipes::GetNamedPipeServerProcessId,
        },
    },
    core::Owned,
};

struct Pair {
    commands: File,
    replies: Mutex<File>,
}

// Keep both client handles alive until the parent has read the final line,
// including a failure before the audio or control threads start.
static PAIR: OnceLock<Pair> = OnceLock::new();

fn parent_pid() -> Result<u32> {
    let mut entry = PROCESSENTRY32W {
        dwSize: size_of::<PROCESSENTRY32W>() as u32,
        ..Default::default()
    };
    // SAFETY: the snapshot returns a new, owned handle. The sized entry is
    // writable and remains live for each synchronous call.
    unsafe {
        let snapshot =
            CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0).map_err(|_| Error::Protocol)?;
        let snapshot = Owned::new(snapshot);
        Process32FirstW(*snapshot, &mut entry).map_err(|_| Error::Protocol)?;
        while entry.th32ProcessID != std::process::id() {
            Process32NextW(*snapshot, &mut entry).map_err(|_| Error::Protocol)?;
        }
    }
    Ok(entry.th32ParentProcessID)
}

fn server_pid(pipe: &File) -> Result<u32> {
    let mut pid = 0;
    // SAFETY: the borrowed file keeps its handle open for the call, and
    // the output points to a writable u32.
    unsafe { GetNamedPipeServerProcessId(HANDLE(pipe.as_raw_handle()), &mut pid) }
        .map_err(|_| Error::Protocol)?;
    Ok(pid)
}

fn open(names: &[String; 2], parent: u32) -> Result<Pair> {
    let qos = (SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS).0;
    let commands = File::options()
        .read(true)
        .share_mode(0)
        .security_qos_flags(qos)
        .open(&names[0])
        .map_err(|_| Error::Protocol)?;
    let replies = File::options()
        .write(true)
        .share_mode(0)
        .security_qos_flags(qos)
        .open(&names[1])
        .map_err(|_| Error::Protocol)?;
    if parent == 0 || server_pid(&commands)? != parent || server_pid(&replies)? != parent {
        return Err(Error::Protocol);
    }
    Ok(Pair {
        commands,
        replies: Mutex::new(replies),
    })
}

pub fn connect(names: &[String; 2]) -> Result<&'static File> {
    PAIR.set(open(names, parent_pid()?)?)
        .map_err(|_| Error::Protocol)?;
    Ok(&PAIR.get().ok_or(Error::Protocol)?.commands)
}

pub fn replies() -> Option<MutexGuard<'static, File>> {
    let pair = PAIR.get()?;
    Some(pair.replies.lock().unwrap_or_else(|e| e.into_inner()))
}

pub fn drain(pipe: &File) -> Result<()> {
    // SAFETY: the terminal writer holds the live, write-only pipe handle.
    unsafe { FlushFileBuffers(HANDLE(pipe.as_raw_handle())) }.map_err(|_| Error::Protocol)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{Read, Write},
        os::windows::io::FromRawHandle,
    };
    use windows::{
        Win32::{
            Storage::FileSystem::{
                FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAGS_AND_ATTRIBUTES, PIPE_ACCESS_INBOUND,
                PIPE_ACCESS_OUTBOUND,
            },
            System::Pipes::{CreateNamedPipeW, PIPE_REJECT_REMOTE_CLIENTS},
        },
        core::HSTRING,
    };

    fn server(name: &str, access: FILE_FLAGS_AND_ATTRIBUTES) -> File {
        // SAFETY: the name is a live UTF-16 string, the descriptor is null
        // and the validated new handle is transferred to File exactly once.
        unsafe {
            let handle = CreateNamedPipeW(
                &HSTRING::from(name),
                access | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_REJECT_REMOTE_CLIENTS,
                1,
                4096,
                4096,
                0,
                None,
            );
            assert!(!handle.is_invalid());
            File::from_raw_handle(handle.0)
        }
    }

    #[test]
    fn only_the_expected_server_can_supply_both_directions() {
        let pid = std::process::id();
        let parent = parent_pid().unwrap();
        assert_ne!(parent, pid);
        assert_ne!(parent, 0);
        let token = format!("{pid:032x}");
        let names = crate::pipe_names(token.as_ref()).unwrap();
        {
            let _in = server(&names[0], PIPE_ACCESS_OUTBOUND);
            let _out = server(&names[1], PIPE_ACCESS_INBOUND);
            assert!(matches!(open(&names, parent), Err(Error::Protocol)));
        }
        let mut to_client = server(&names[0], PIPE_ACCESS_OUTBOUND);
        let mut from_client = server(&names[1], PIPE_ACCESS_INBOUND);
        let mut pair = open(&names, pid).unwrap();
        to_client.write_all(b"S").unwrap();
        let mut command = [0];
        pair.commands.read_exact(&mut command).unwrap();
        assert_eq!(&command, b"S");
        let output = pair.replies.get_mut().unwrap();
        crate::send(output, format_args!("READY")).unwrap();
        let mut response = [0; 6];
        from_client.read_exact(&mut response).unwrap();
        assert_eq!(&response, b"READY\n");
        drain(output).unwrap();
    }
}
