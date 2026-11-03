"""Desktops: the window desktop plus one fullscreen desktop per task inside
EDIT (src/wmcore.asm "Desktops"). CTRL+SHIFT+C= (desk_next, from the IRQ)
cycles them; a fullscreen desktop that comes back gets a 0 "key" from
kbd_getchar and EDIT repaints itself. While a fullscreen desktop shows,
window output stays in the window buffers.

Integration tests drive the keyboard from Python: KERNAL GETIN ($FFE4) is
trapped and answered from a script, and a "DESK" entry fires a simulated
IRQ running desk_next the next time some task enters its key-wait loop.
"""
from __future__ import annotations

from conftest import RV
from test_str import place_str
from test_parser import _eval

KERNAL_GETIN = 0xFFE4
SCREEN = 0x0400
WM_FLAGS = 0x50
F1 = 0x85
STEPS = 60_000_000
DESK = "DESK"


def scr(h, col, row):
    return h.mpu.memory[SCREEN + row * 40 + col]


def mem(h, name, i=0):
    return h.mpu.memory[h.sym[name] + i]


def poke(h, name, value, i=0):
    h.mpu.memory[h.sym[name] + i] = value


class Spin:
    """Keys script entry: run fn at the next key-wait loop entry (also when
    the waiting task has no focus, unlike a plain callable)."""

    def __init__(self, fn=lambda: None):
        self.fn = fn


class Keys:
    """Script the keyboard. Entries: an int = the next GETIN result; a
    callable = run it at the next GETIN (snapshots), then go on; DESK = a
    CTRL+SHIFT+C= IRQ at the next key-wait loop entry (GETIN says "no key"
    meanwhile). An empty script answers "no key" forever."""

    def __init__(self, h, script):
        self.h = h
        self.script = list(script)
        self.stub = h.scratch + 0xF80
        code = [0x48, 0x8A, 0x48, 0x98, 0x48,              # pha txa pha tya pha
                0x20, h.sym["desk_next"] & 0xFF, h.sym["desk_next"] >> 8,
                0x68, 0xA8, 0x68, 0xAA, 0x68, 0x40]        # pla tay pla tax pla rti
        for i, b in enumerate(code):
            h.mpu.memory[self.stub + i] = b
        self.spin = h.sym["kbd_getchar_spin"]
        mock = h.kernal_mock
        self.orig = mock.step_hook
        mock.step_hook = self.hook

    def _irq(self):
        m = self.h.mpu
        for b in (m.pc >> 8, m.pc & 0xFF, m.p & ~0x10):
            m.memory[0x100 + m.sp] = b
            m.sp = (m.sp - 1) & 0xFF
        m.p |= 0x04
        m.pc = self.stub

    def hook(self):
        m = self.h.mpu
        if m.pc == self.spin and self.script and isinstance(self.script[0], Spin):
            self.script.pop(0).fn()
            return self.orig()
        if m.pc == self.spin and self.script and self.script[0] == DESK:
            self.script.pop(0)
            self._irq()
            return True
        if m.pc == KERNAL_GETIN:
            while self.script and callable(self.script[0]):
                self.script.pop(0)()
            a = self.script.pop(0) if self.script and isinstance(self.script[0], int) else 0
            m.a = a
            m.p = (m.p & ~0x82) | (0x02 if a == 0 else 0) | (a & 0x80)
            self.h.kernal_mock._simulate_rts()
            return True
        return self.orig()


def run(h, src):
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=STEPS)
    return h.read_word(RV)


def ret_str(h):
    obj = h.read_word(h.read_word(RV))
    return bytes(h.mpu.memory[obj + 2 + i] for i in range(h.read_word(obj)))


# --- kernel state, unit level ------------------------------------------------

def test_lock_shows_fullscreen_desktop(h):
    poke(h, "TASK_FOCUS", 0)
    h.call("wm_screen_lock")
    assert mem(h, "t_desk") == 2
    assert mem(h, "DESK_VIS") == 0
    assert mem(h, "TASK_FOCUS") == 0
    assert h.mpu.memory[WM_FLAGS] & 6 == 6       # raw writes + window desktop hidden


def test_unlock_brings_window_desktop_back(h):
    h.call("wm_screen_lock")
    h.call("wm_screen_unlock")
    assert mem(h, "t_desk") == 0
    assert mem(h, "DESK_VIS") == 0xFF
    assert h.mpu.memory[WM_FLAGS] & 6 == 0
    assert mem(h, "WM_REFRESH_PENDING") == 2     # focus given: raise its window


def test_unlock_without_desktop_is_noop(h):
    h.call("wm_screen_unlock")
    assert mem(h, "DESK_VIS") == 0xFF
    assert mem(h, "WM_REFRESH_PENDING") == 0


def test_idle_paint_drops_request_without_wm(h):
    # The request is raised without the WM too (EDIT left, CTRL+C=); the
    # idle paint drops it instead of leaving every parser_stmt to call
    # wm_stmt_paint for the rest of the session.
    h.call("wm_screen_lock")
    h.call("wm_screen_unlock")
    assert mem(h, "WM_REFRESH_PENDING") == 2
    h.call("wm_idle_paint")
    assert mem(h, "WM_REFRESH_PENDING") == 0


def test_stmt_paint_drops_request_without_wm(h):
    poke(h, "WM_REFRESH_PENDING", 1)
    run(h, 'A = 1')
    assert mem(h, "WM_REFRESH_PENDING") == 0


def test_desk_next_without_wm_keeps_edit(h):
    h.call("wm_screen_lock")
    h.call("desk_next")
    assert mem(h, "DESK_VIS") == 0
    assert mem(h, "DESK_REDRAW") == 0


def _two_tasks_wm_on(h):
    """WM on, task 1 alive on the window desktop with the focus; task 0
    (running) enters EDIT."""
    h.mpu.memory[WM_FLAGS] = 1
    poke(h, "t_state", 1, 1)
    poke(h, "TASK_FOCUS", 1)
    h.call("wm_screen_lock")
    assert mem(h, "DESK0_FOCUS") == 1
    assert mem(h, "TASK_FOCUS") == 0


def test_desk_next_cycles_window_and_edit_desktops(h):
    _two_tasks_wm_on(h)
    h.call("desk_next")                          # → window desktop
    assert mem(h, "DESK_VIS") == 0xFF
    assert mem(h, "TASK_FOCUS") == 1             # focus back where it was
    assert h.mpu.memory[WM_FLAGS] & 4 == 0
    assert mem(h, "WM_REFRESH_PENDING") == 2     # focus given: raise its window
    h.call("desk_next")                          # → EDIT again
    assert mem(h, "DESK_VIS") == 0
    assert mem(h, "TASK_FOCUS") == 0
    assert mem(h, "DESK_REDRAW") == 1
    assert h.mpu.memory[WM_FLAGS] & 4 == 4


def test_window_desktop_skipped_without_a_task_for_it(h):
    # Only the REPL, and it is inside EDIT: nobody could use the window
    # desktop, so the switch stays on EDIT (no dead screen).
    h.mpu.memory[WM_FLAGS] = 1
    h.call("wm_screen_lock")
    h.call("desk_next")
    assert mem(h, "DESK_VIS") == 0
    assert mem(h, "TASK_FOCUS") == 0


def test_desk_next_between_two_edits(h):
    # Tasks 0 and 2 both in EDIT, task 1 on the window desktop.
    _two_tasks_wm_on(h)
    poke(h, "t_state", 1, 2)
    poke(h, "t_desk", 2, 2)
    h.call("desk_next")                          # 0 → 2
    assert mem(h, "DESK_VIS") == 2 and mem(h, "TASK_FOCUS") == 2
    h.call("desk_next")                          # 2 → window desktop
    assert mem(h, "DESK_VIS") == 0xFF and mem(h, "TASK_FOCUS") == 1
    h.call("desk_next")                          # → 0
    assert mem(h, "DESK_VIS") == 0 and mem(h, "TASK_FOCUS") == 0


def test_focus_next_skips_fullscreen_owner(h):
    poke(h, "t_state", 1, 1)
    poke(h, "t_state", 1, 2)
    poke(h, "t_desk", 2, 1)
    poke(h, "TASK_FOCUS", 0)
    h.call("task_focus_next")
    assert mem(h, "TASK_FOCUS") == 2


def test_focus_next_nobody_when_all_in_edit(h):
    poke(h, "t_desk", 2, 0)
    h.call("task_focus_next")
    assert mem(h, "TASK_FOCUS") == 0xFF


def test_focus_cur_none_without_focus(h):
    poke(h, "TASK_FOCUS", 0xFF)
    h.write_word(0x10, 0x1234)
    h.call("wm_focus_cur")
    assert h.read_word(0x10) == 0


def test_hidden_window_desktop_write_stays_in_buffer(h):
    # WM on + window desktop hidden: a write lands in the target only.
    buf = h.scratch + 0x800
    h.write_word(h.sym["wm_buf"], buf)
    poke(h, "wm_w", 10)
    poke(h, "wm_h", 5)
    h.write_word(h.sym["wm_map_base"], h.scratch + 0x900)   # MAP: all zeros
    poke(h, "wm_idx", 0)
    h.mpu.memory[0x33] = 0
    h.mpu.memory[0x34] = 0
    h.mpu.memory[SCREEN] = 0x20
    h.mpu.memory[WM_FLAGS] = 5
    h.call("screen_put_char", a=0x41)
    assert h.mpu.memory[buf] == 0x01
    assert h.mpu.memory[SCREEN] == 0x20
    h.mpu.memory[WM_FLAGS] = 1                   # shown: written through
    h.mpu.memory[0x34] = 0
    h.call("screen_put_char", a=0x42)
    assert h.mpu.memory[SCREEN] == 0x02


def test_kbd_getchar_redraw_key_for_fullscreen_owner(hd):
    h = hd
    Keys(h, [0x41])
    h.mpu.memory[WM_FLAGS] = 2                   # running task owns a desktop
    poke(h, "DESK_REDRAW", 1)
    h.call("kbd_getchar")
    assert h.mpu.a == 0
    assert mem(h, "DESK_REDRAW") == 0
    h.call("kbd_getchar")
    assert h.mpu.a == 0x41


def test_kbd_getchar_no_redraw_key_for_window_task(hd):
    h = hd
    Keys(h, [0x41])
    poke(h, "DESK_REDRAW", 1)
    h.call("kbd_getchar")
    assert h.mpu.a == 0x41
    assert mem(h, "DESK_REDRAW") == 1


def test_switch_in_sets_raw_bit_from_t_desk(h):
    poke(h, "t_desk", 2, 0)
    poke(h, "ts_target", 0)
    h.mpu.memory[WM_FLAGS] = 1
    h.call("ts_load_target_zp")
    assert h.mpu.memory[WM_FLAGS] == 3
    poke(h, "t_desk", 0, 0)
    h.call("ts_load_target_zp")
    assert h.mpu.memory[WM_FLAGS] == 1


def test_task_exit_path_releases_desktop(h):
    # desk_release drops the running task's desktop (task exit, panics).
    h.mpu.memory[WM_FLAGS] = 1
    h.call("wm_screen_lock")
    h.call("wm_panic_reset")
    assert mem(h, "t_desk") == 0
    assert mem(h, "DESK_VIS") == 0xFF
    assert h.mpu.memory[WM_FLAGS] & 6 == 0


# --- EDIT on its desktop, end to end ----------------------------------------

def _wm_edit(hw, edit_plugin_record):
    hw.kernal_mock.files[b"EDIT"] = edit_plugin_record
    return hw


START = ('IMPORT "WM"\n'
         'W = WM.WINDOW(X=0, Y=10, W=10, H=5, T="T")\n')


def test_getc_paints_while_waiting(hw):
    # GETC waits through kbd_getchar: a repaint requested while it waits
    # (focus change, another task's exit) runs in the wait loop, not only
    # at the next statement boundary.
    h = hw
    pend = h.sym["WM_REFRESH_PENDING"]
    Keys(h, [lambda: poke(h, "WM_REFRESH_PENDING", 1), 0, 0x41])
    run(h, START + 'GETC()')                       # GETC is the last statement
    assert ret_str(h) == b"A"
    assert h.mpu.memory[pend] == 0


def test_edit_repaints_when_its_desktop_returns(hw, edit_plugin_record):
    h = _wm_edit(hw, edit_plugin_record)
    seen = {}

    def on_window_desktop():
        seen["border"] = scr(h, 0, 10)
        seen["h"] = scr(h, 0, 0)

    def back_in_edit():
        seen["h2"] = scr(h, 0, 0), scr(h, 1, 0)
        seen["border2"] = scr(h, 0, 10)

    # A second task waits for a key on the window desktop (it repaints it).
    Keys(h, [DESK, on_window_desktop, DESK, back_in_edit, F1])
    # IMPORT form: the plugin lives in SYS, one copy shared by every task.
    run(h, START + 'T = SPAWN("INPUT()")\nIMPORT "EDIT"\nEDIT("HI")')
    assert ret_str(h) == b"HI"
    assert seen["border"] == 0x70                # window desktop painted over EDIT
    assert seen["h"] != 0x08
    assert seen["h2"] == (0x08, 0x09)            # EDIT repainted its text
    assert seen["border2"] != 0x70
    assert mem(h, "DESK_VIS") == 0xFF
    assert mem(h, "TASK_FOCUS") == 0


def test_window_desktop_repaints_without_a_key_wait(hw, edit_plugin_record):
    # The only other task never reads the keyboard: the repaint after the
    # desktop switch must still happen (at its statement boundaries).
    h = _wm_edit(hw, edit_plugin_record)
    seen = {}

    def on_window_desktop():
        seen["border"] = scr(h, 0, 10)
        seen["h"] = scr(h, 0, 0)

    Keys(h, [DESK, Spin(), Spin(), Spin(on_window_desktop), DESK, F1])
    run(h, START + 'T = SPAWN("WHILE 1:\\n  YIELD()")\nIMPORT "EDIT"\nEDIT("HI")')
    assert ret_str(h) == b"HI"
    assert seen["border"] == 0x70
    assert seen["h"] != 0x08


def test_window_output_waits_while_edit_shows(hw, edit_plugin_record):
    h = _wm_edit(hw, edit_plugin_record)
    seen = {}

    def during_edit():
        seen["edit"] = scr(h, 0, 0), scr(h, 20, 0), scr(h, 21, 1)

    def on_window_desktop():
        seen["desk0"] = scr(h, 20, 0), scr(h, 21, 1)

    task = 'V = WM.WINDOW(X=20, Y=0, W=10, H=5, T=\\"V\\")\\nPRINT(\\"ZZ\\")\\nINPUT()'
    Keys(h, [0, 0, 0, during_edit, DESK, on_window_desktop, DESK, F1])
    run(h, START + f'T = SPAWN("{task}")\nE = LOAD("EDIT")\nE("HI")')
    assert ret_str(h) == b"HI"
    # The task opened its window and printed while EDIT showed: nothing of
    # it reached the screen...
    assert seen["edit"] == (0x08, 0x20, 0x20)
    # ...until the window desktop came back and was repainted.
    assert seen["desk0"] == (0x70, 0x1A)


def test_other_tasks_run_during_edit_with_wm(hw, edit_plugin_record):
    h = _wm_edit(hw, edit_plugin_record)
    Keys(h, [0, 0, F1])
    src = (START + 'L = [0]\nT = SPAWN("L[0] = 1", <"L": L>)\n'
           'E = LOAD("EDIT")\nS = E()\nL[0]')
    run(h, src)
    assert _eval_last_int(h) == 1


def test_edit_is_modal_without_wm(hd, edit_plugin_record):
    h = hd
    h.kernal_mock.files[b"EDIT"] = edit_plugin_record
    Keys(h, [0, 0, F1])
    src = ('L = [0]\nT = SPAWN("L[0] = 1", <"L": L>)\n'
           'E = LOAD("EDIT")\nS = E()\nL[0]')
    run(h, src)
    assert _eval_last_int(h) == 0


def _eval_last_int(h):
    rv = h.read_word(RV)
    return h.read_word(rv)          # inline int: H_PTR = low 16 bits
