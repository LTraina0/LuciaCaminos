//! Read the enabled Adaptive Sync bit from the Intel output driving a GDI source.
//! All driver and topology queries run on the present policy's background thread.
use std::ffi::{CStr, c_void};
use std::sync::OnceLock;
use windows::Win32::Devices::Display::*;
use windows::Win32::Foundation::LUID;
use windows::Win32::System::LibraryLoader::{
    GetProcAddress, LOAD_LIBRARY_SEARCH_SYSTEM32, LoadLibraryExW,
};
use windows::core::{PCSTR, w};

fn target(device: &CStr) -> Option<(LUID, u32)> {
    let mut paths = 0;
    let mut modes = 0;
    // SAFETY: sizes are provided by Windows. If the topology changes between calls,
    // QueryDisplayConfig fails and the policy retries on its next periodic update.
    unsafe {
        GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut paths, &mut modes)
            .ok()
            .ok()?;
        let mut p = vec![DISPLAYCONFIG_PATH_INFO::default(); paths as usize];
        let mut m = vec![DISPLAYCONFIG_MODE_INFO::default(); modes as usize];
        QueryDisplayConfig(
            QDC_ONLY_ACTIVE_PATHS,
            &mut paths,
            p.as_mut_ptr(),
            &mut modes,
            m.as_mut_ptr(),
            None,
        )
        .ok()
        .ok()?;
        let mut result = None;
        for path in &p[..paths as usize] {
            let mut name = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
            name.header = DISPLAYCONFIG_DEVICE_INFO_HEADER {
                r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
                size: size_of_val(&name) as u32,
                adapterId: path.sourceInfo.adapterId,
                id: path.sourceInfo.id,
            };
            if DisplayConfigGetDeviceInfo(&mut name.header) == 0
                && name
                    .viewGdiDeviceName
                    .iter()
                    .copied()
                    .take_while(|&c| c != 0)
                    .eq(device.to_bytes().iter().copied().map(u16::from))
            {
                // One source can be cloned to multiple physical targets.
                if result.is_some() {
                    return None;
                }
                result = Some((path.targetInfo.adapterId, path.targetInfo.id));
            }
        }
        result
    }
}

type Handle = *mut c_void;
type Enumerate = unsafe extern "C" fn(Handle, *mut u32, *mut Handle) -> u32;
type DeviceProperties = unsafe extern "C" fn(Handle, *mut Device) -> u32;
type DisplayProperties = unsafe extern "C" fn(Handle, *mut Display) -> u32;

// Prefixes and opaque unused fields of the IGCL 1.1 x64 ABI (igcl_api.h).
// A version of zero requests the release fields only.
#[repr(C)]
struct Init {
    size: u32,
    version: u32,
    app: u32,
    flags: u32,
    supported: u32,
    uuid: [u32; 4],
}
#[repr(C, align(8))]
struct Device {
    size: u32,
    version: u32,
    luid: *mut LUID,
    luid_size: u32,
    unused: [u8; 300],
}
#[repr(C, align(8))]
struct Display {
    size: u32,
    version: u32,
    target: u32,
    unused_encoder: [u32; 9],
    config: u32,
    enabled: u32,
    supported: u32,
    unused_timing: [u32; 35],
}
const _: () = {
    assert!(size_of::<Init>() == 36 && size_of::<Device>() == 320 && size_of::<Display>() == 200);
    assert!(
        std::mem::offset_of!(Display, target) == 8 && std::mem::offset_of!(Display, enabled) == 52
    );
};

struct Driver {
    handle: usize,
    devices: Enumerate,
    outputs: Enumerate,
    device: DeviceProperties,
    display: DisplayProperties,
}

fn driver() -> Option<&'static Driver> {
    static DRIVER: OnceLock<Option<Driver>> = OnceLock::new();
    DRIVER
        .get_or_init(|| {
            // SAFETY: resolve the exact IGCL declarations from the system driver's DLL;
            // all functions and the initialized API handle live for the process lifetime.
            unsafe {
                let dll = LoadLibraryExW(w!("ControlLib.dll"), None, LOAD_LIBRARY_SEARCH_SYSTEM32)
                    .ok()?;
                macro_rules! entry {
                    ($name:expr, $ty:ty) => {
                        std::mem::transmute::<unsafe extern "system" fn() -> isize, $ty>(
                            GetProcAddress(dll, PCSTR::from_raw($name.as_ptr().cast()))?,
                        )
                    };
                }
                let devices = entry!(c"ctlEnumerateDevices", Enumerate);
                let outputs = entry!(c"ctlEnumerateDisplayOutputs", Enumerate);
                let device = entry!(c"ctlGetDeviceProperties", DeviceProperties);
                let display = entry!(c"ctlGetDisplayProperties", DisplayProperties);
                let init = entry!(
                    c"ctlInit",
                    unsafe extern "C" fn(*mut Init, *mut Handle) -> u32
                );
                let mut args = Init {
                    size: size_of::<Init>() as u32,
                    version: 0,
                    app: 0x10001,
                    flags: 0,
                    supported: 0,
                    uuid: [0; 4],
                };
                let mut h = std::ptr::null_mut();
                if init(&mut args, &mut h) != 0 || h.is_null() {
                    return None;
                }
                Some(Driver {
                    handle: h as usize,
                    devices,
                    outputs,
                    device,
                    display,
                })
            }
        })
        .as_ref()
}

fn handles(parent: Handle, get: Enumerate) -> Option<Vec<Handle>> {
    let mut count = 0;
    // SAFETY: the IGCL enumeration contract supplies the count first, accepts capacity on entry,
    // and fills up to that capacity. A changing topology is retried at the next poll.
    unsafe {
        if get(parent, &mut count, std::ptr::null_mut()) != 0 || count == 0 {
            return None;
        }
        let mut out = vec![std::ptr::null_mut(); count as usize];
        if get(parent, &mut count, out.as_mut_ptr()) != 0 || count as usize > out.len() {
            return None;
        }
        out.truncate(count as usize);
        Some(out)
    }
}

pub(super) fn enabled(device_name: &CStr) -> Option<bool> {
    let (luid, id) = target(device_name)?;
    let d = driver()?;
    for adapter in handles(d.handle as Handle, d.devices)? {
        let mut reported = LUID::default();
        let mut props = Device {
            size: size_of::<Device>() as u32,
            version: 0,
            luid: &mut reported,
            luid_size: size_of::<LUID>() as u32,
            unused: [0; 300],
        };
        // SAFETY: live enumerated adapter and writable versioned properties with a real LUID buffer.
        if unsafe { (d.device)(adapter, &mut props) } != 0 || reported != luid {
            continue;
        }
        for output in handles(adapter, d.outputs)? {
            let mut info = Display {
                size: size_of::<Display>() as u32,
                version: 0,
                target: 0,
                unused_encoder: [0; 9],
                config: 0,
                enabled: 0,
                supported: 0,
                unused_timing: [0; 35],
            };
            // SAFETY: live output and appropriately sized, aligned versioned destination.
            if unsafe { (d.display)(output, &mut info) } == 0
                && info.config & 1 != 0
                && info.target == id
            {
                // CTL_STD_DISPLAY_FEATURE_FLAG_ADAPTIVESYNC_VRR in FeatureEnabledFlags.
                return Some(info.enabled & 8 != 0);
            }
        }
    }
    None
}
