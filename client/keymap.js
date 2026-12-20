'use strict';

// KeyboardEvent.code names a physical key position, independent of the Windows keyboard
// layout. Sending the matching macOS virtual key code means the Mac's own input source
// decides which character it produces, exactly like a USB keyboard plugged into the Mac.
// Values are Carbon kVK_* codes from <HIToolbox/Events.h>.
const MAC_KEYCODES = Object.freeze({
  KeyA: 0x00, KeyS: 0x01, KeyD: 0x02, KeyF: 0x03, KeyH: 0x04, KeyG: 0x05, KeyZ: 0x06, KeyX: 0x07,
  KeyC: 0x08, KeyV: 0x09, IntlBackslash: 0x0A, KeyB: 0x0B, KeyQ: 0x0C, KeyW: 0x0D, KeyE: 0x0E, KeyR: 0x0F,
  KeyY: 0x10, KeyT: 0x11, Digit1: 0x12, Digit2: 0x13, Digit3: 0x14, Digit4: 0x15, Digit6: 0x16, Digit5: 0x17,
  Equal: 0x18, Digit9: 0x19, Digit7: 0x1A, Minus: 0x1B, Digit8: 0x1C, Digit0: 0x1D, BracketRight: 0x1E, KeyO: 0x1F,
  KeyU: 0x20, BracketLeft: 0x21, KeyI: 0x22, KeyP: 0x23, Enter: 0x24, KeyL: 0x25, KeyJ: 0x26, Quote: 0x27,
  KeyK: 0x28, Semicolon: 0x29, Backslash: 0x2A, Comma: 0x2B, Slash: 0x2C, KeyN: 0x2D, KeyM: 0x2E, Period: 0x2F,
  Tab: 0x30, Space: 0x31, Backquote: 0x32, Backspace: 0x33, Escape: 0x35,
  MetaRight: 0x36, MetaLeft: 0x37, OSRight: 0x36, OSLeft: 0x37,
  ShiftLeft: 0x38, CapsLock: 0x39, AltLeft: 0x3A, ControlLeft: 0x3B,
  ShiftRight: 0x3C, AltRight: 0x3D, ControlRight: 0x3E, Fn: 0x3F,
  F17: 0x40, NumpadDecimal: 0x41, NumpadMultiply: 0x43, NumpadAdd: 0x45, NumLock: 0x47,
  NumpadDivide: 0x4B, NumpadEnter: 0x4C, NumpadSubtract: 0x4E, F18: 0x4F, F19: 0x50, NumpadEqual: 0x51,
  Numpad0: 0x52, Numpad1: 0x53, Numpad2: 0x54, Numpad3: 0x55, Numpad4: 0x56,
  Numpad5: 0x57, Numpad6: 0x58, Numpad7: 0x59, F20: 0x5A, Numpad8: 0x5B, Numpad9: 0x5C,
  IntlYen: 0x5D, IntlRo: 0x5E, NumpadComma: 0x5F,
  F5: 0x60, F6: 0x61, F7: 0x62, F3: 0x63, F8: 0x64, F9: 0x65, Lang2: 0x66, F11: 0x67, Lang1: 0x68,
  F13: 0x69, F16: 0x6A, F14: 0x6B, F10: 0x6D, ContextMenu: 0x6E, F12: 0x6F, F15: 0x71,
  Insert: 0x72, Help: 0x72, Home: 0x73, PageUp: 0x74, Delete: 0x75, F4: 0x76, End: 0x77,
  F2: 0x78, PageDown: 0x79, F1: 0x7A, ArrowLeft: 0x7B, ArrowRight: 0x7C, ArrowDown: 0x7D, ArrowUp: 0x7E,
  // PC-only keys, mapped to the keys a full-size Mac keyboard has in the same place.
  PrintScreen: 0x69, ScrollLock: 0x6B, Pause: 0x71,
});

// Volume and media keys are "system defined" events on macOS (NX_KEYTYPE_*).
const MEDIA_KEYS = Object.freeze({
  AudioVolumeUp: 0, AudioVolumeDown: 1, AudioVolumeMute: 7,
  MediaPlayPause: 16, MediaTrackNext: 17, MediaTrackPrevious: 18,
});

// How the laptop's Ctrl / Win / Alt keys become Control / Option / Command.
const MODIFIER_LAYOUTS = Object.freeze({
  mac: {
    label: 'Mac positions: Alt = ⌘ Command, Win = ⌥ Option',
    swap: { AltLeft: 'MetaLeft', MetaLeft: 'AltLeft', AltRight: 'MetaRight', MetaRight: 'AltRight' },
  },
  pc: {
    label: 'PC keyboard: Win = ⌘ Command, Alt = ⌥ Option',
    swap: {},
  },
  windows: {
    label: 'Windows habits: Ctrl = ⌘ Command, Win = ⌃ Control',
    swap: { ControlLeft: 'MetaLeft', MetaLeft: 'ControlLeft', ControlRight: 'MetaRight', MetaRight: 'ControlRight' },
  },
});

// Named keys used by the "Send to the Mac" shortcuts.
const COMBO_KEYS = Object.freeze({
  cmd: 0x37, opt: 0x3A, ctrl: 0x3B, shift: 0x38,
  esc: 0x35, space: 0x31, tab: 0x30, up: 0x7E, q: 0x0C, 4: 0x15,
});
