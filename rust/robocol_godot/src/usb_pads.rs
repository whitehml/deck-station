//! `UsbPads`: reads wired XInput gamepads directly over USB on macOS, where no
//! driver exists for them, and hands their reports to GDScript, which feeds
//! them into Godot's `Input` as ordinary joypad events. See `xinput` for the
//! protocol. On every other platform the OS already drives these pads, so the
//! node stays idle and `is_supported()` is false.

use std::sync::mpsc::{Receiver, Sender, TryRecvError};
use std::sync::{Arc, atomic::AtomicBool, atomic::Ordering};

use godot::classes::Node;
use godot::prelude::*;

use crate::xinput::{self, PadReport};

// Only the macOS reader thread constructs these.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) enum UsbEvent {
    Connected { id: u32, name: String },
    Report { id: u32, report: PadReport },
    Disconnected { id: u32 },
    Warning(String),
}

#[derive(GodotClass)]
#[class(base=Node)]
pub struct UsbPads {
    base: Base<Node>,
    events: Option<Receiver<UsbEvent>>,
    stop: Arc<AtomicBool>,
}

#[godot_api]
impl INode for UsbPads {
    fn init(base: Base<Node>) -> Self {
        UsbPads {
            base,
            events: None,
            stop: Arc::new(AtomicBool::new(false)),
        }
    }

    fn process(&mut self, _delta: f64) {
        let mut batch = Vec::new();
        while let Some(events) = &self.events {
            match events.try_recv() {
                Ok(event) => batch.push(event),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    self.events = None;
                    break;
                }
            }
        }
        for event in batch {
            self.dispatch(event);
        }
    }

    fn exit_tree(&mut self) {
        self.stop_watching();
    }
}

#[godot_api]
impl UsbPads {
    #[signal]
    fn pad_connected(id: i64, name: GString);
    /// `axes` is LX, LY, RX, RY, LT, RT in Godot's conventions; bit `n` of
    /// `buttons` is Godot's `JoyButton` `n`.
    #[signal]
    fn pad_report(id: i64, buttons: i64, axes: PackedFloat32Array);
    #[signal]
    fn pad_disconnected(id: i64);

    /// True where this node actually reads pads (macOS).
    #[func]
    fn is_supported() -> bool {
        cfg!(target_os = "macos")
    }

    /// Starts watching USB for XInput pads. Safe to call more than once.
    #[func]
    fn start(&mut self) {
        if self.events.is_some() || !Self::is_supported() {
            return;
        }
        let (tx, rx) = std::sync::mpsc::channel();
        self.stop = Arc::new(AtomicBool::new(false));
        spawn_watcher(tx, self.stop.clone());
        self.events = Some(rx);
    }

    #[func]
    fn stop_watching(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        self.events = None;
    }
}

impl UsbPads {
    fn dispatch(&mut self, event: UsbEvent) {
        match event {
            UsbEvent::Connected { id, name } => {
                godot_print!("UsbPads: {name} connected over USB (pad {id})");
                self.signals()
                    .pad_connected()
                    .emit(i64::from(id), &GString::from(&name));
            }
            UsbEvent::Report { id, report } => {
                let axes = PackedFloat32Array::from(&report.axes()[..]);
                self.signals().pad_report().emit(
                    i64::from(id),
                    i64::from(xinput::godot_buttons(report.buttons)),
                    &axes,
                );
            }
            UsbEvent::Disconnected { id } => {
                godot_print!("UsbPads: pad {id} disconnected");
                self.signals().pad_disconnected().emit(i64::from(id));
            }
            UsbEvent::Warning(message) => godot_warn!("UsbPads: {message}"),
        }
    }
}

#[cfg(target_os = "macos")]
fn spawn_watcher(tx: Sender<UsbEvent>, stop: Arc<AtomicBool>) {
    std::thread::spawn(move || mac::watch(&tx, &stop));
}

#[cfg(not(target_os = "macos"))]
fn spawn_watcher(_tx: Sender<UsbEvent>, _stop: Arc<AtomicBool>) {}

#[cfg(target_os = "macos")]
mod mac {
    use std::collections::{HashMap, HashSet};
    use std::sync::mpsc::Sender;
    use std::sync::{Arc, atomic::AtomicBool, atomic::Ordering};
    use std::time::{Duration, Instant};

    use nusb::descriptors::TransferType;
    use nusb::transfer::{Direction, In, Interrupt, TransferError};
    use nusb::{DeviceId, DeviceInfo, Interface, MaybeFuture};

    use super::UsbEvent;
    use crate::xinput;

    const RESCAN: Duration = Duration::from_secs(1);
    const RETRY_AFTER_FAILURE: Duration = Duration::from_secs(5);
    const READ_WAIT: Duration = Duration::from_millis(200);
    const IN_FLIGHT: usize = 2;

    /// Re-scans the bus once a second; a pad gets its own reader thread for as
    /// long as it stays plugged in, so unplug/replug just works.
    pub(super) fn watch(tx: &Sender<UsbEvent>, stop: &Arc<AtomicBool>) {
        let mut readers: HashMap<DeviceId, Arc<AtomicBool>> = HashMap::new();
        let mut failed: HashMap<DeviceId, Instant> = HashMap::new();
        // Warn once per pad: one held by another driver would otherwise log
        // every retry.
        let mut warned: HashSet<DeviceId> = HashSet::new();
        let mut next_id: u32 = 0;
        while !stop.load(Ordering::Relaxed) {
            readers.retain(|_, alive| alive.load(Ordering::Relaxed));
            failed.retain(|_, at| at.elapsed() < RETRY_AFTER_FAILURE);
            match nusb::list_devices().wait() {
                Ok(devices) => {
                    for info in devices {
                        let key = info.id();
                        if readers.contains_key(&key) || failed.contains_key(&key) {
                            continue;
                        }
                        let Some(name) = pad_name(&info) else {
                            continue;
                        };
                        match open_pad(&info) {
                            Ok((interface, endpoint)) => {
                                let alive = Arc::new(AtomicBool::new(true));
                                readers.insert(key, alive.clone());
                                let id = next_id;
                                next_id = next_id.wrapping_add(1);
                                if tx.send(UsbEvent::Connected { id, name }).is_err() {
                                    return;
                                }
                                let (tx, stop) = (tx.clone(), stop.clone());
                                std::thread::spawn(move || {
                                    read(id, &interface, endpoint, &tx, &stop);
                                    alive.store(false, Ordering::Relaxed);
                                });
                            }
                            Err(message) => {
                                failed.insert(key, Instant::now());
                                if warned.insert(key) {
                                    let warning = format!("can't open {name}: {message}");
                                    if tx.send(UsbEvent::Warning(warning)).is_err() {
                                        return;
                                    }
                                }
                            }
                        }
                    }
                }
                Err(e) => {
                    let _ = tx.send(UsbEvent::Warning(format!("USB scan failed: {e}")));
                }
            }
            std::thread::sleep(RESCAN);
        }
    }

    fn pad_name(info: &DeviceInfo) -> Option<String> {
        let known = xinput::known_pad_name(info.vendor_id(), info.product_id());
        let speaks_xinput = info
            .interfaces()
            .any(|i| xinput::is_xinput_interface(i.class(), i.subclass(), i.protocol()));
        if known.is_none() && !speaks_xinput {
            return None;
        }
        Some(
            info.product_string()
                .map(str::to_string)
                .or_else(|| known.map(str::to_string))
                .unwrap_or_else(|| "XInput Gamepad".to_string()),
        )
    }

    /// With no driver attached, macOS leaves these pads unconfigured, so there
    /// is no interface to claim until we pick the configuration ourselves.
    fn open_pad(info: &DeviceInfo) -> Result<(Interface, u8), String> {
        let device = info.open().wait().map_err(|e| e.to_string())?;
        if device.active_configuration().is_err() {
            let value = device
                .configurations()
                .next()
                .map_or(1, |c| c.configuration_value());
            device
                .set_configuration(value)
                .wait()
                .map_err(|e| format!("set configuration: {e}"))?;
        }
        let config = device
            .active_configuration()
            .map_err(|e| format!("no active configuration: {e}"))?;
        for group in config.interfaces() {
            let alt = group.first_alt_setting();
            if !xinput::is_xinput_interface(alt.class(), alt.subclass(), alt.protocol()) {
                continue;
            }
            let Some(endpoint) = alt.endpoints().find(|ep| {
                ep.transfer_type() == TransferType::Interrupt && ep.direction() == Direction::In
            }) else {
                continue;
            };
            let address = endpoint.address();
            let interface = device
                .claim_interface(group.interface_number())
                .wait()
                .map_err(|e| format!("claim interface: {e}"))?;
            return Ok((interface, address));
        }
        Err("no XInput interface found".to_string())
    }

    fn read(
        id: u32,
        interface: &Interface,
        address: u8,
        tx: &Sender<UsbEvent>,
        stop: &Arc<AtomicBool>,
    ) {
        let mut endpoint = match interface.endpoint::<Interrupt, In>(address) {
            Ok(ep) => ep,
            Err(e) => {
                let _ = tx.send(UsbEvent::Warning(format!("pad {id}: {e}")));
                let _ = tx.send(UsbEvent::Disconnected { id });
                return;
            }
        };
        let len = endpoint.max_packet_size().max(32);
        for _ in 0..IN_FLIGHT {
            let buffer = endpoint.allocate(len);
            endpoint.submit(buffer);
        }
        let mut last: Option<xinput::PadReport> = None;
        while !stop.load(Ordering::Relaxed) {
            let Some(done) = endpoint.wait_next_complete(READ_WAIT) else {
                continue;
            };
            match done.status {
                Ok(()) => {
                    let data = &done.buffer[..done.actual_len.min(done.buffer.len())];
                    if let Some(report) = xinput::parse(data)
                        && last != Some(report)
                    {
                        last = Some(report);
                        if tx.send(UsbEvent::Report { id, report }).is_err() {
                            break;
                        }
                    }
                }
                Err(TransferError::Disconnected | TransferError::Fault) => break,
                Err(_) => {}
            }
            let buffer = endpoint.allocate(len);
            endpoint.submit(buffer);
        }
        endpoint.cancel_all();
        let _ = tx.send(UsbEvent::Disconnected { id });
    }
}
