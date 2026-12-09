//! Select the native DXGI present interval for the output containing the game window.
//! Swap-chain creation and resize flags remain constant for the lifetime of the chain.
use std::ffi::CStr;
use std::time::{Duration, Instant};
use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Dxgi::{DXGI_PRESENT, DXGI_PRESENT_ALLOW_TEARING};
use windows::Win32::Graphics::Gdi::{
    GetMonitorInfoA, HMONITOR, MONITOR_DEFAULTTONEAREST, MONITORINFOEXA, MonitorFromWindow,
};

pub(super) fn monitor_info(monitor: HMONITOR) -> Option<MONITORINFOEXA> {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn SetThreadDpiAwarenessContext(context: isize) -> isize;
    }
    let mut info = MONITORINFOEXA::default();
    info.monitorInfo.cbSize = size_of::<MONITORINFOEXA>() as u32;
    // SAFETY: request physical pixels; restore the caller's previous thread context.
    let ok = unsafe {
        let previous = SetThreadDpiAwarenessContext(-4);
        let ok = GetMonitorInfoA(monitor, &mut info.monitorInfo).as_bool();
        if previous != 0 {
            SetThreadDpiAwarenessContext(previous);
        }
        ok
    };
    ok.then_some(info)
}

pub(super) fn output(hwnd: HWND) -> HMONITOR {
    // SAFETY: only queries the monitor with the largest intersection.
    unsafe { MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST) }
}

pub(super) fn extent(info: &MONITORINFOEXA) -> (u32, u32) {
    let r = info.monitorInfo.rcMonitor;
    (
        (r.right - r.left).max(0) as u32,
        (r.bottom - r.top).max(0) as u32,
    )
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Vrr {
    Nvidia(u32),
    Intel(bool),
    Unknown,
    Pending,
}

fn select_interval(
    manual: Option<u32>,
    vrr: Vrr,
    can_tear: bool,
    oversized: bool,
) -> (u32, DXGI_PRESENT) {
    // NVIDIA V1 reports enabled, possible, requested and actual scanout separately.
    // Possible + requested also lets a configured, idle display enter VRR mode.
    let fixed = match vrr {
        Vrr::Nvidia(bits) => bits & 0x11 == 0 && bits & 6 != 6,
        Vrr::Intel(enabled) => !enabled,
        Vrr::Pending => true,
        Vrr::Unknown => false, // preserve upstream for an output the drivers cannot report
    };
    let interval = manual.unwrap_or(u32::from(fixed || oversized));
    let flags = if interval == 0 && can_tear && !oversized {
        DXGI_PRESENT_ALLOW_TEARING
    } else {
        DXGI_PRESENT(0)
    };
    (interval, flags)
}

type Query = (usize, std::ffi::CString);
struct Probe {
    ask: std::sync::mpsc::Sender<Query>,
    answers: std::sync::mpsc::Receiver<(usize, Vrr)>,
}

impl Probe {
    fn new() -> Option<Self> {
        let (ask, requests) = std::sync::mpsc::channel::<Query>();
        let (answer, answers) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("larp display policy".into())
            .spawn(move || {
                for (monitor, device) in requests {
                    let vrr = crate::nvapi::display_vrr(&device)
                        .map(Vrr::Nvidia)
                        .or_else(|| crate::intel_vrr::enabled(&device).map(Vrr::Intel))
                        .unwrap_or(Vrr::Unknown);
                    if answer.send((monitor, vrr)).is_err() {
                        break;
                    }
                }
            })
            .ok()?;
        Some(Self { ask, answers })
    }
}

pub(super) struct Policy {
    manual: Option<u32>,
    probe: Option<Probe>,
    monitor: Option<usize>,
    vrr: Vrr,
    size: Option<(u32, u32)>,
    last_parameters: Option<(u32, DXGI_PRESENT)>,
    check_window: Instant,
    check_driver: Instant,
}

impl Policy {
    pub(super) fn new(probe_windows: bool, no_tearing: bool) -> Self {
        let manual = if no_tearing {
            Some(1)
        } else {
            std::env::var("LARP_SYNC_INTERVAL")
                .ok()
                .and_then(|v| match v.trim() {
                    "0" => Some(0),
                    "1" => Some(1),
                    _ => None,
                })
        };
        let now = Instant::now();
        let probe = if probe_windows && manual.is_none() {
            Probe::new()
        } else {
            None
        };
        Self {
            manual,
            probe,
            monitor: None,
            vrr: Vrr::Unknown,
            size: None,
            last_parameters: None,
            check_window: now,
            check_driver: now,
        }
    }

    pub(super) fn refresh(&mut self, hwnd: HWND, buffer_changed: bool) {
        let now = Instant::now();
        let monitor = output(hwnd);
        let key = monitor.0 as usize;
        let changed = self.monitor != Some(key);
        if changed || buffer_changed || now >= self.check_window {
            self.check_window = now + Duration::from_millis(250);
            let info = monitor_info(monitor);
            self.size = info.as_ref().map(extent);
            if changed || now >= self.check_driver {
                let device = info.as_ref().map(|i| {
                    // SAFETY: GetMonitorInfoA terminated the name in this local buffer.
                    unsafe { CStr::from_ptr(i.szDevice.as_ptr()) }
                });
                if changed {
                    self.vrr = Vrr::Pending;
                }
                let queued = self
                    .probe
                    .as_ref()
                    .zip(device)
                    .is_some_and(|(p, name)| p.ask.send((key, name.to_owned())).is_ok());
                if !queued {
                    self.vrr = Vrr::Unknown;
                }
                if changed {
                    tracing::info!(?device, manual = ?self.manual, "presenting window moved to output");
                }
                self.monitor = Some(key);
                self.check_driver = now + Duration::from_secs(10);
            }
            if let Some(probe) = &self.probe {
                for (which, state) in probe.answers.try_iter() {
                    if which == key && self.vrr != state {
                        self.vrr = state;
                        tracing::info!(?state, "presentation policy for window output");
                    }
                }
            }
        }
    }

    #[cfg(test)]
    pub(super) fn reported(&self) -> bool {
        !matches!(self.vrr, Vrr::Pending | Vrr::Unknown)
    }

    pub(super) fn oversized(&self, size: (u32, u32)) -> Option<bool> {
        self.size.map(|(w, h)| size.0 > w || size.1 > h)
    }

    pub(super) fn parameters(&mut self, size: (u32, u32), can_tear: bool) -> (u32, DXGI_PRESENT) {
        let answer = select_interval(self.manual, self.vrr, can_tear, self.oversized(size) == Some(true));
        if self.last_parameters != Some(answer) {
            tracing::info!(interval = answer.0, flags = answer.1.0, ?size, vrr = ?self.vrr, "native present parameters");
            self.last_parameters = Some(answer);
        }
        answer
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn moving_to_another_output_invalidates_policy_before_next_refresh_tick() {
        // Model a known previous output and move to the live desktop's monitor
        // without a buffer resize or waiting for the periodic metadata check.
        let hwnd = unsafe { windows::Win32::UI::WindowsAndMessaging::GetDesktopWindow() };
        let monitor = output(hwnd).0 as usize;
        assert_ne!(monitor, 0);
        let mut policy = Policy::new(false, false);
        policy.monitor = Some(usize::MAX);
        policy.vrr = Vrr::Intel(true);
        policy.check_window = Instant::now() + Duration::from_secs(60);

        policy.refresh(hwnd, false);

        assert_eq!(policy.monitor, Some(monitor));
        assert_ne!(policy.vrr, Vrr::Intel(true));
    }

    #[test]
    fn output_changes_and_overrides_never_pair_tearing_with_vsync() {
        let sync = (1, DXGI_PRESENT(0));
        let variable = (0, DXGI_PRESENT_ALLOW_TEARING);
        assert_eq!(select_interval(None, Vrr::Nvidia(0), true, false), sync);
        assert_eq!(select_interval(None, Vrr::Nvidia(2), true, false), sync);
        assert_eq!(select_interval(None, Vrr::Intel(false), true, false), sync);
        assert_eq!(
            select_interval(None, Vrr::Intel(true), true, false),
            variable
        );
        assert_eq!(select_interval(None, Vrr::Pending, true, false), sync);
        for bits in [1, 6, 16] {
            assert_eq!(
                select_interval(None, Vrr::Nvidia(bits), true, false),
                variable
            );
        }
        assert_eq!(select_interval(None, Vrr::Unknown, true, false), variable);
        assert_eq!(select_interval(Some(1), Vrr::Nvidia(16), true, false), sync);
        assert_eq!(
            select_interval(Some(0), Vrr::Nvidia(0), true, false),
            variable
        );
        assert_eq!(select_interval(None, Vrr::Nvidia(16), true, true), sync);
        assert_eq!(
            select_interval(Some(0), Vrr::Nvidia(0), false, false),
            (0, DXGI_PRESENT(0))
        );
    }

    #[test]
    #[ignore = "requires two active outputs, a native D3D12 adapter and an interactive Windows desktop"]
    fn follow_hidden_window_across_outputs() {
        verify_hidden_window(true, false);
    }

    #[test]
    #[ignore = "requires one active output, a native D3D12 adapter and an interactive Windows desktop"]
    fn present_hidden_window_on_single_output() {
        verify_hidden_window(false, false);
    }

    #[test]
    #[ignore = "requires one active output and a D3D12 adapter; run in a separate test process"]
    fn restore_minimized_borderless_on_private_desktop() {
        use windows::Win32::System::StationsAndDesktops::*;
        use windows::core::{HSTRING, PCWSTR};
        // Create a desktop for this test thread. It is never made the input desktop.
        let name = HSTRING::from(format!("LarpWindowTest-{}", std::process::id()));
        unsafe {
            let access = DESKTOP_CREATEWINDOW.0 | DESKTOP_READOBJECTS.0 | DESKTOP_WRITEOBJECTS.0;
            let desktop = CreateDesktopW(&name, PCWSTR::null(), None, DESKTOP_CONTROL_FLAGS(0), access, None).unwrap();
            let handle = desktop.0 as usize;
            let result = std::thread::spawn(move || {
                SetThreadDesktop(HDESK(handle as _)).unwrap();
                verify_hidden_window(false, true);
            }).join();
            CloseDesktop(desktop).unwrap();
            if let Err(error) = result { std::panic::resume_unwind(error); }
        }
    }

    fn verify_hidden_window(across_outputs: bool, exercise_minimize: bool) {
        use windows::Win32::Foundation::{LPARAM, RECT};
        use windows::Win32::Graphics::Direct3D::D3D_FEATURE_LEVEL_11_0;
        use windows::Win32::Graphics::Direct3D12::*;
        use windows::Win32::Graphics::Dxgi::{Common::*, *};
        use windows::Win32::Graphics::Gdi::{EnumDisplayMonitors, HDC};
        use windows::Win32::UI::WindowsAndMessaging::*;
        use windows::core::{BOOL, w};
        unsafe extern "system" fn collect(
            h: HMONITOR,
            _: HDC,
            rect: *mut RECT,
            ctx: LPARAM,
        ) -> BOOL {
            // SAFETY: EnumDisplayMonitors calls synchronously with the rectangle and our list.
            unsafe {
                (*(ctx.0 as *mut Vec<(HMONITOR, RECT)>)).push((h, *rect));
            }
            BOOL(1)
        }
        // SAFETY: standard HWND class and live DXGI/D3D12 objects within the current process.
        unsafe {
            let mut outputs: Vec<(HMONITOR, RECT)> = Vec::new();
            assert!(
                EnumDisplayMonitors(
                    None,
                    None,
                    Some(collect),
                    LPARAM((&mut outputs as *mut _) as isize)
                )
                .as_bool()
            );
            if across_outputs {
                assert!(outputs.len() >= 2, "connect two outputs before the monitor-move test");
            } else {
                assert_eq!(outputs.len(), 1, "enable exactly one output for the single-output test");
            }
            let hwnd = CreateWindowExW(
                WINDOW_EX_STYLE::default(),
                w!("STATIC"),
                w!("Larp display test"),
                WS_POPUP,
                0,
                0,
                64,
                64,
                None,
                None,
                None,
                None,
            )
            .unwrap();
            assert!(!IsWindowVisible(hwnd).as_bool());
            let factory: IDXGIFactory6 = CreateDXGIFactory2(DXGI_CREATE_FACTORY_FLAGS(0)).unwrap();
            let adapter: IDXGIAdapter1 = factory
                .EnumAdapterByGpuPreference(0, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE)
                .unwrap();
            let mut device: Option<ID3D12Device> = None;
            D3D12CreateDevice(&adapter, D3D_FEATURE_LEVEL_11_0, &mut device).unwrap();
            let queue: ID3D12CommandQueue = device
                .unwrap()
                .CreateCommandQueue(&D3D12_COMMAND_QUEUE_DESC::default())
                .unwrap();
            let desc = DXGI_SWAP_CHAIN_DESC1 {
                Width: 64,
                Height: 64,
                Format: DXGI_FORMAT_R8G8B8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
                BufferCount: 2,
                SwapEffect: DXGI_SWAP_EFFECT_FLIP_DISCARD,
                Flags: DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING.0 as u32,
                ..Default::default()
            };
            let swap = factory
                .CreateSwapChainForHwnd(&queue, hwnd, &desc, None, None)
                .unwrap();
            let mut policy = Policy::new(true, false);
            assert!(
                policy.manual.is_none(),
                "clear overrides before the hardware test"
            );
            let return_output = outputs.first().filter(|_| across_outputs);
            for &(monitor, rect) in outputs.iter().chain(return_output) {
                SetWindowPos(
                    hwnd,
                    None,
                    (rect.left + rect.right) / 2,
                    (rect.top + rect.bottom) / 2,
                    64,
                    64,
                    SWP_NOACTIVATE | SWP_NOZORDER,
                )
                .unwrap();
                assert_eq!(output(hwnd), monitor);
                let until = Instant::now() + Duration::from_secs(12);
                let (interval, flags) = loop {
                    policy.refresh(hwnd, false);
                    let values = policy.parameters((64, 64), true);
                    if policy.monitor == Some(monitor.0 as usize) && policy.vrr != Vrr::Pending {
                        break values;
                    }
                    assert!(Instant::now() < until, "display driver probe timed out");
                    std::thread::sleep(Duration::from_millis(20));
                };
                let info = monitor_info(monitor).unwrap();
                let name = CStr::from_ptr(info.szDevice.as_ptr());
                let result = swap.Present(interval, flags);
                println!(
                    "{name:?}: {:?}, interval={interval}, flags={:#x}, Present={:#x}",
                    policy.vrr, flags.0, result.0
                );
                if exercise_minimize {
                    // DWM may report an occluded surface on a non-input desktop.
                    assert!(matches!(result, windows::Win32::Foundation::S_OK | windows::Win32::Foundation::DXGI_STATUS_OCCLUDED));
                } else {
                    assert_eq!(result, windows::Win32::Foundation::S_OK);
                }
                assert!(!IsWindowVisible(hwnd).as_bool());
                assert_ne!(
                    policy.vrr,
                    Vrr::Unknown,
                    "driver could not report VRR for {name:?}"
                );
            }
            drop(swap);
            for &(monitor, rect) in &outputs {
                SetWindowPos(hwnd, None, (rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2, 64, 64,
                    SWP_NOACTIVATE | SWP_NOZORDER).unwrap();
                assert_eq!(output(hwnd), monitor);
                crate::host::verify_chain_extent_transitions(hwnd, extent(&monitor_info(monitor).unwrap()), exercise_minimize);
            }
            if across_outputs {
                crate::host::verify_chain_monitor_moves(hwnd, &outputs);
            }
            assert!(!IsWindowVisible(hwnd).as_bool());
            DestroyWindow(hwnd).unwrap();
        }
    }
}
