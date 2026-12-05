// ============================================================================
// NanoAPK Finder — 100% Procedural ARM64 (AArch64) NativeActivity Engine
// ============================================================================
// - Zero XML layouts, zero PNG/SVG/TTF assets, zero Dalvik/ART UI classes.
// - Direct pixel rendering into ANativeWindow_Buffer (RGBA_8888).
// - Real-time bitwise procedural palette & 8x8 packed monochrome bitmap font.
// - Direct Linux AArch64 syscalls (mmap, munmap, read) via `svc #0`.
// - Fast ARM64 in-memory JSON/HTML pattern scanner for:
//     Aptoide (ws75 JSON API), F-Droid (HTML + v1 API), Uptodown, APKMirror.
// ============================================================================

.text
.align 2

// --- Linux AArch64 Syscalls ---
.equ SYS_READ,      63
.equ SYS_MUNMAP,    215
.equ SYS_MMAP,      222
.equ PROT_RW,       3
.equ MAP_PRIV_ANON, 0x22

// --- Heap Memory Layout (512 KB mmap) ---
.equ HEAP_SIZE,     524288
.equ OFF_HTTP1,     0x00000     // 256 KB primary HTTP response buffer
.equ HTTP1_MAX,     0x3FFF0
.equ OFF_HTTP2,     0x40000     // 128 KB secondary HTTP response buffer
.equ HTTP2_MAX,     0x1FFF0
.equ OFF_RESULTS,   0x60000     // 16 * 384 = 6144 bytes
.equ RES_STRIDE,    384
.equ RES_TITLE,     0           // 64 bytes
.equ RES_VER,       64          // 24 bytes
.equ RES_SRC,       88          // 16 bytes
.equ RES_URL,       104         // 256 bytes
.equ RES_TYPE,      360         // 4 bytes (0=direct, 1=uptodown, 2=apkmirror)
.equ MAX_RESULTS,   16

.equ OFF_QUERY,     0x62000     // 64B  (4KB aligned)
.equ OFF_STATUS,    0x63000     // 128B (4KB aligned)
.equ OFF_URL,       0x64000     // 512B (4KB aligned)
.equ OFF_DEST,      0x65000     // 512B (4KB aligned)
.equ OFF_TEMP,      0x66000     // 256B (4KB aligned)
.equ OFF_NUM,       0x67000     // 64B  (4KB aligned)

// --- NDK / Input Constants ---
.equ CMD_SET_WIN,   1
.equ CMD_CLR_WIN,   2
.equ CMD_SET_INP,   3
.equ CMD_CLR_INP,   4
.equ CMD_DESTROY,   5
.equ CMD_REDRAW,    6

.equ ALOOPER_PREP_NONCB, 1
.equ ALOOPER_EVENT_IN,   1
.equ AINPUT_TYPE_KEY,    1
.equ AINPUT_TYPE_MOTION, 2
.equ AMOTION_DOWN,       0
.equ AMOTION_UP,         1
.equ AMOTION_MOVE,       2
.equ AKEY_DOWN,          0
.equ AKEY_MULTI,         2

.equ STATE_IDLE,         0
.equ STATE_SEARCHING,    1
.equ STATE_DOWNLOADING,  2

.equ BUF_VIRTUAL_W,      360

// ============================================================================
// Entry point spawned by glue.c: void* asm_main_thread(void* arg)
// ============================================================================
.globl asm_main_thread
.type asm_main_thread, %function
asm_main_thread:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    // Reset runtime flags for clean activity restarts
    adrp x1, g_running
    mov w0, #1
    str w0, [x1, :lo12:g_running]
    adrp x1, g_window
    str xzr, [x1, :lo12:g_window]
    adrp x1, g_input
    str xzr, [x1, :lo12:g_input]
    adrp x1, g_app_state
    str wzr, [x1, :lo12:g_app_state]

    // 1. Allocate 512 KB working heap via Linux mmap syscall
    mov x0, #0
    mov x1, #HEAP_SIZE
    mov x2, #PROT_RW
    mov x3, #MAP_PRIV_ANON
    mov x4, #-1
    mov x5, #0
    mov x8, #SYS_MMAP
    svc #0
    cmn x0, #4095
    b.hi .Lmain_exit

    adrp x1, g_heap
    str x0, [x1, :lo12:g_heap]
    mov x19, x0                 // x19 = g_heap base

    // Zero-init query & set initial status string
    add x0, x19, #OFF_QUERY
    strb wzr, [x0]
    add x0, x19, #OFF_STATUS
    adrp x1, str_ready
    add x1, x1, :lo12:str_ready
    mov w2, #120
    bl asm_strncpy

    // Prepare destination APK path: <data_dir>/nano_dl.apk
    bl jni_get_data_dir
    mov x20, x0
    add x0, x19, #OFF_DEST
    mov x1, x20
    mov w2, #460
    bl asm_strncpy
    add x0, x19, #OFF_DEST
    adrp x1, str_apk_suffix
    add x1, x1, :lo12:str_apk_suffix
    bl asm_strcat

    // 2. Prepare ALooper & attach command pipe fd
    mov w0, #ALOOPER_PREP_NONCB
    bl ALooper_prepare
    adrp x1, g_looper
    str x0, [x1, :lo12:g_looper]
    mov x20, x0                 // x20 = looper

    bl glue_get_pipe_fd
    adrp x1, g_pipe_fd
    str w0, [x1, :lo12:g_pipe_fd]

    mov x1, x0                  // fd
    mov x0, x20                 // looper
    mov w2, #1                  // ident = 1 (pipe)
    mov w3, #ALOOPER_EVENT_IN
    mov x4, #0
    mov x5, #0
    bl ALooper_addFd

    // 3. Main Event + Render Loop
.Lloop_top:
    adrp x0, g_running
    ldr w0, [x0, :lo12:g_running]
    cbz w0, .Lloop_cleanup

    adrp x0, g_window
    ldr x0, [x0, :lo12:g_window]
    cmp x0, #0
    cset w1, ne
    mov w0, #20                 // 20ms (~50fps) when window active
    mov w2, #-1                 // -1 (wait indefinitely) when paused
    csel w0, w0, w2, ne
    mov x1, #0
    mov x2, #0
    mov x3, #0
    bl ALooper_pollOnce

    cmp w0, #1
    b.eq .Lhandle_pipe
    cmp w0, #2
    b.eq .Lhandle_input
    b .Lmaybe_render

.Lhandle_pipe:
    sub sp, sp, #16
    adrp x1, g_pipe_fd
    ldr w0, [x1, :lo12:g_pipe_fd]
    mov x1, sp
    mov x2, #1
    mov x8, #SYS_READ
    svc #0
    cmp x0, #1
    ldrb w21, [sp]
    add sp, sp, #16
    b.ne .Lmaybe_render

    cmp w21, #CMD_SET_WIN
    b.eq .Lcmd_set_win
    cmp w21, #CMD_CLR_WIN
    b.eq .Lcmd_clr_win
    cmp w21, #CMD_SET_INP
    b.eq .Lcmd_set_inp
    cmp w21, #CMD_CLR_INP
    b.eq .Lcmd_clr_inp
    cmp w21, #CMD_DESTROY
    b.eq .Lcmd_destroy
    b .Lmaybe_render

.Lcmd_set_win:
    mov w0, #1
    bl glue_ack_window
    adrp x1, g_window
    str x0, [x1, :lo12:g_window]
    cbz x0, .Lmaybe_render
    mov x21, x0
    bl ANativeWindow_getWidth
    mov w22, w0
    mov x0, x21
    bl ANativeWindow_getHeight
    // Compute virtual height preserving aspect ratio: h = (360 * win_h) / win_w
    cmp w22, #1
    b.lt .Lskip_geom
    cmp w0, #1
    b.lt .Lskip_geom
    adrp x1, g_win_w
    str w22, [x1, :lo12:g_win_w]
    adrp x1, g_win_h
    str w0, [x1, :lo12:g_win_h]
    mov w2, #BUF_VIRTUAL_W
    mul w0, w0, w2
    udiv w0, w0, w22
    cmp w0, #320
    mov w3, #320
    csel w0, w3, w0, lt
    adrp x1, g_buf_w
    str w2, [x1, :lo12:g_buf_w]
    adrp x1, g_buf_h
    str w0, [x1, :lo12:g_buf_h]
    mov w2, w0                  // height (save before overwriting x1!)
    mov x0, x21                 // ANativeWindow*
    mov w1, #BUF_VIRTUAL_W      // width = 360
    mov w3, #1                  // WINDOW_FORMAT_RGBA_8888
    bl ANativeWindow_setBuffersGeometry
.Lskip_geom:
    b .Lmaybe_render

.Lcmd_clr_win:
    adrp x1, g_window
    str xzr, [x1, :lo12:g_window]
    mov w0, #0
    bl glue_ack_window
    b .Lloop_top

.Lcmd_set_inp:
    mov w0, #1
    bl glue_ack_input
    adrp x1, g_input
    str x0, [x1, :lo12:g_input]
    cbz x0, .Lmaybe_render
    adrp x1, g_looper
    ldr x1, [x1, :lo12:g_looper]
    mov w2, #2                  // ident = 2 (input)
    mov x3, #0
    mov x4, #0
    bl AInputQueue_attachLooper
    b .Lmaybe_render

.Lcmd_clr_inp:
    adrp x1, g_input
    ldr x0, [x1, :lo12:g_input]
    cbz x0, .Lclr_inp_done
    str xzr, [x1, :lo12:g_input]
    bl AInputQueue_detachLooper
.Lclr_inp_done:
    mov w0, #0
    bl glue_ack_input
    b .Lmaybe_render

.Lcmd_destroy:
    adrp x1, g_running
    str wzr, [x1, :lo12:g_running]
    adrp x1, g_window
    str xzr, [x1, :lo12:g_window]
    bl glue_ack_cmd
    b .Lloop_cleanup

.Lhandle_input:
    bl process_input_events

.Lmaybe_render:
    adrp x0, g_window
    ldr x0, [x0, :lo12:g_window]
    cbz x0, .Lloop_top
    bl render_frame
    b .Lloop_top

.Lloop_cleanup:
    adrp x0, g_heap
    ldr x0, [x0, :lo12:g_heap]
    cbz x0, .Lmain_exit
    mov x1, #HEAP_SIZE
    mov x8, #SYS_MUNMAP
    svc #0

.Lmain_exit:
    mov x0, #0
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Input Event Processing (Touch + Android Soft Keyboard)
// ============================================================================
process_input_events:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x0, g_input
    ldr x19, [x0, :lo12:g_input]
    cbz x19, .Linp_done

.Linp_next:
    sub sp, sp, #16
    mov x0, x19
    mov x1, sp
    bl AInputQueue_getEvent
    ldr x20, [sp]               // x20 = AInputEvent*
    add sp, sp, #16
    cmp w0, #0
    b.lt .Linp_done

    mov x0, x19
    mov x1, x20
    bl AInputQueue_preDispatchEvent
    cbnz w0, .Linp_next

    mov x0, x20
    bl AInputEvent_getType
    cmp w0, #AINPUT_TYPE_MOTION
    b.eq .Linp_motion
    cmp w0, #AINPUT_TYPE_KEY
    b.eq .Linp_key
    mov w21, #0
    b .Linp_finish

.Linp_motion:
    mov x0, x20
    bl handle_touch_event
    mov w21, #1
    b .Linp_finish

.Linp_key:
    mov x0, x20
    bl handle_key_event
    mov w21, w0

.Linp_finish:
    mov x0, x19
    mov x1, x20
    mov w2, w21
    bl AInputQueue_finishEvent
    b .Linp_next

.Linp_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Touch Handler: maps native window coords -> virtual 360xH buffer coords
// ============================================================================
handle_touch_event:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    mov x19, x0                 // AInputEvent*
    bl AMotionEvent_getAction
    and w20, w0, #0xff          // action

    mov x0, x19
    mov x1, #0
    bl AMotionEvent_getX
    fcvtzs w21, s0              // raw X

    mov x0, x19
    mov x1, #0
    bl AMotionEvent_getY
    fcvtzs w22, s0              // raw Y

    // Scale X, Y -> virtual buffer coordinates
    adrp x0, g_win_w
    ldr w1, [x0, :lo12:g_win_w]
    adrp x0, g_buf_w
    ldr w2, [x0, :lo12:g_buf_w]
    cmp w1, #1
    b.lt .Ltouch_ret
    mul w21, w21, w2
    sdiv w21, w21, w1           // x21 = vx

    adrp x0, g_win_h
    ldr w1, [x0, :lo12:g_win_h]
    adrp x0, g_buf_h
    ldr w2, [x0, :lo12:g_buf_h]
    cmp w1, #1
    b.lt .Ltouch_ret
    mul w22, w22, w2
    sdiv w22, w22, w1           // x22 = vy

    cmp w20, #AMOTION_DOWN
    b.eq .Ltouch_down
    cmp w20, #AMOTION_MOVE
    b.eq .Ltouch_move
    cmp w20, #AMOTION_UP
    b.eq .Ltouch_up
    b .Ltouch_ret

.Ltouch_down:
    adrp x0, g_touch_down
    mov w1, #1
    str w1, [x0, :lo12:g_touch_down]
    adrp x0, g_touch_y0
    str w22, [x0, :lo12:g_touch_y0]
    adrp x0, g_scroll_y
    ldr w1, [x0, :lo12:g_scroll_y]
    adrp x0, g_scroll_y0
    str w1, [x0, :lo12:g_scroll_y0]
    adrp x0, g_drag_dist
    str wzr, [x0, :lo12:g_drag_dist]
    b .Ltouch_ret

.Ltouch_move:
    adrp x0, g_touch_down
    ldr w1, [x0, :lo12:g_touch_down]
    cbz w1, .Ltouch_ret
    adrp x0, g_touch_y0
    ldr w1, [x0, :lo12:g_touch_y0]
    sub w2, w1, w22             // dy = y0 - vy
    cmp w2, #0
    cneg w3, w2, lt             // abs(dy)
    adrp x0, g_drag_dist
    ldr w4, [x0, :lo12:g_drag_dist]
    cmp w3, w4
    csel w4, w3, w4, gt
    str w4, [x0, :lo12:g_drag_dist]

    adrp x0, g_scroll_y0
    ldr w1, [x0, :lo12:g_scroll_y0]
    add w1, w1, w2
    bl clamp_scroll
    b .Ltouch_ret

.Ltouch_up:
    adrp x0, g_touch_down
    str wzr, [x0, :lo12:g_touch_down]
    adrp x0, g_drag_dist
    ldr w0, [x0, :lo12:g_drag_dist]
    cmp w0, #12
    b.gt .Ltouch_ret             // Was a scroll drag, not a tap

    // --- Hit-testing taps ---
    // 1. Search bar area: y in [31, 61]
    cmp w22, #31
    b.lt .Lcheck_list_tap
    cmp w22, #61
    b.gt .Lcheck_list_tap

    cmp w21, #286
    b.ge .Ltap_go_btn
    // Tapped search box -> activate & show soft keyboard
    adrp x0, g_kb_active
    mov w1, #1
    str w1, [x0, :lo12:g_kb_active]
    mov w0, #1
    bl jni_show_keyboard
    b .Ltouch_ret

.Ltap_go_btn:
    mov w0, #0
    bl jni_show_keyboard
    bl start_search_async
    b .Ltouch_ret

.Lcheck_list_tap:
    // 2. Bottom [CLR] button: y >= buf_h - 42 && x >= 292
    adrp x0, g_buf_h
    ldr w1, [x0, :lo12:g_buf_h]
    sub w2, w1, #44
    cmp w22, w2
    b.lt .Lcheck_card_tap
    cmp w21, #292
    b.lt .Ltouch_ret
    // Clear query & results if idle
    adrp x0, g_app_state
    ldr w1, [x0, :lo12:g_app_state]
    cbnz w1, .Ltouch_ret
    adrp x0, g_heap
    ldr x0, [x0, :lo12:g_heap]
    add x1, x0, #OFF_QUERY
    strb wzr, [x1]
    adrp x2, g_query_len
    str wzr, [x2, :lo12:g_query_len]
    adrp x2, g_result_cnt
    str wzr, [x2, :lo12:g_result_cnt]
    adrp x2, g_scroll_y
    str wzr, [x2, :lo12:g_scroll_y]
    add x0, x0, #OFF_STATUS
    adrp x1, str_ready
    add x1, x1, :lo12:str_ready
    mov w2, #120
    bl asm_strncpy
    b .Ltouch_ret

.Lcheck_card_tap:
    // 3. Result list card tap: y in [84, buf_h - 44)
    cmp w22, #84
    b.lt .Ltouch_ret
    adrp x0, g_scroll_y
    ldr w1, [x0, :lo12:g_scroll_y]
    sub w0, w22, #84
    add w0, w0, w1
    mov w1, #44
    udiv w0, w0, w1             // idx = (vy - 84 + scroll_y) / 44
    adrp x2, g_result_cnt
    ldr w2, [x2, :lo12:g_result_cnt]
    cmp w0, w2
    b.ge .Ltouch_ret
    bl start_download_async

.Ltouch_ret:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Keyboard Handler: processes Android AKEYCODE_* events into QUERY_BUF
// Returns w0 = 1 if consumed, 0 otherwise
// ============================================================================
handle_key_event:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]

    mov x19, x0
    bl AKeyEvent_getAction
    cmp w0, #AKEY_DOWN
    b.eq .Lkey_go
    cmp w0, #AKEY_MULTI
    b.ne .Lkey_ignore

.Lkey_go:
    mov x0, x19
    bl AKeyEvent_getKeyCode
    mov w20, w0

    // Backspace (AKEYCODE_DEL = 67)
    cmp w20, #67
    b.eq .Lkey_del

    // Enter (66) or Numpad Enter (160)
    cmp w20, #66
    b.eq .Lkey_enter
    cmp w20, #160
    b.eq .Lkey_enter

    // Map keycode -> ASCII character in w0
    cmp w20, #29                // A..Z = 29..54
    b.lt .Lchk_digits
    cmp w20, #54
    b.gt .Lchk_digits
    add w0, w20, #('a' - 29)
    b .Lkey_append

.Lchk_digits:
    cmp w20, #7                 // 0..9 = 7..16
    b.lt .Lchk_punct
    cmp w20, #16
    b.gt .Lchk_punct
    add w0, w20, #('0' - 7)
    b .Lkey_append

.Lchk_punct:
    cmp w20, #62                // SPACE
    mov w1, #' '
    b.eq .Lkey_set1
    cmp w20, #56                // PERIOD
    mov w1, #'.'
    b.eq .Lkey_set1
    cmp w20, #69                // MINUS
    mov w1, #'-'
    b.eq .Lkey_set1
    cmp w20, #76                // SLASH
    mov w1, #'/'
    b.eq .Lkey_set1
    b .Lkey_ignore

.Lkey_set1:
    mov w0, w1

.Lkey_append:
    adrp x1, g_query_len
    ldr w2, [x1, :lo12:g_query_len]
    cmp w2, #31                 // Fit cleanly inside search box (32 chars)
    b.ge .Lkey_consumed
    adrp x3, g_heap
    ldr x3, [x3, :lo12:g_heap]
    add x3, x3, #OFF_QUERY
    strb w0, [x3, x2]
    add w2, w2, #1
    strb wzr, [x3, x2]
    str w2, [x1, :lo12:g_query_len]
    b .Lkey_consumed

.Lkey_del:
    adrp x1, g_query_len
    ldr w2, [x1, :lo12:g_query_len]
    cbz w2, .Lkey_consumed
    sub w2, w2, #1
    str w2, [x1, :lo12:g_query_len]
    adrp x3, g_heap
    ldr x3, [x3, :lo12:g_heap]
    add x3, x3, #OFF_QUERY
    strb wzr, [x3, x2]
    b .Lkey_consumed

.Lkey_enter:
    mov w0, #0
    bl jni_show_keyboard
    bl start_search_async

.Lkey_consumed:
    mov w0, #1
    b .Lkey_ret

.Lkey_ignore:
    mov w0, #0

.Lkey_ret:
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ============================================================================
// Clamp g_scroll_y in w1 to [0, max_scroll]
// ============================================================================
clamp_scroll:
    adrp x2, g_result_cnt
    ldr w2, [x2, :lo12:g_result_cnt]
    mov w3, #44
    mul w2, w2, w3              // total_h
    adrp x3, g_buf_h
    ldr w3, [x3, :lo12:g_buf_h]
    sub w3, w3, #132            // visible list height = buf_h - 84 - 48
    subs w2, w2, w3
    csel w2, wzr, w2, lt        // max_scroll = max(0, total_h - list_h)
    cmp w1, #0
    csel w1, wzr, w1, lt
    cmp w1, w2
    csel w1, w2, w1, gt
    adrp x0, g_scroll_y
    str w1, [x0, :lo12:g_scroll_y]
    ret

// ============================================================================
// Background Search & Download Launchers
// ============================================================================
start_search_async:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    adrp x0, g_app_state
    ldr w1, [x0, :lo12:g_app_state]
    cbnz w1, .Lssa_ret          // Busy searching or downloading
    adrp x1, g_query_len
    ldr w1, [x1, :lo12:g_query_len]
    cbz w1, .Lssa_ret           // Empty query
    mov w1, #STATE_SEARCHING
    str w1, [x0, :lo12:g_app_state]
    adrp x0, search_worker
    add x0, x0, :lo12:search_worker
    mov x1, #0
    bl jni_spawn_thread
.Lssa_ret:
    ldp x29, x30, [sp], #16
    ret

start_download_async:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov w2, w0                  // selected index
    adrp x0, g_app_state
    ldr w1, [x0, :lo12:g_app_state]
    cbnz w1, .Lsda_ret
    adrp x3, g_sel_idx
    str w2, [x3, :lo12:g_sel_idx]
    adrp x3, g_dl_pct
    str wzr, [x3, :lo12:g_dl_pct]
    adrp x3, g_dl_kb
    str wzr, [x3, :lo12:g_dl_kb]
    adrp x3, g_tot_kb
    str wzr, [x3, :lo12:g_tot_kb]
    mov w1, #STATE_DOWNLOADING
    str w1, [x0, :lo12:g_app_state]
    adrp x0, download_worker
    add x0, x0, :lo12:download_worker
    mov x1, #0
    bl jni_spawn_thread
.Lsda_ret:
    ldp x29, x30, [sp], #16
    ret

// ============================================================================
// Background Worker: Multi-Source Search (Aptoide, F-Droid, Uptodown, APKMirror)
// ============================================================================
search_worker:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    // Reset results & scroll
    adrp x0, g_result_cnt
    str wzr, [x0, :lo12:g_result_cnt]
    adrp x0, g_scroll_y
    str wzr, [x0, :lo12:g_scroll_y]

    // URL-encode query into OFF_TEMP
    add x0, x19, #OFF_QUERY
    add x1, x19, #OFF_TEMP
    bl url_encode

    // 1. Aptoide JSON API
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_aptoide
    add x1, x1, :lo12:str_srch_aptoide
    mov w2, #120
    bl asm_strncpy
    bl query_aptoide

    // 2. F-Droid HTML + v1 JSON API
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_fdroid
    add x1, x1, :lo12:str_srch_fdroid
    mov w2, #120
    bl asm_strncpy
    bl query_fdroid

    // 3. Uptodown HTML
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_uptodown
    add x1, x1, :lo12:str_srch_uptodown
    mov w2, #120
    bl asm_strncpy
    bl query_uptodown

    // 4. APKMirror HTML
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_apkmirror
    add x1, x1, :lo12:str_srch_apkmirror
    mov w2, #120
    bl asm_strncpy
    bl query_apkmirror

    // Build summary status: "FOUND N APKS - TAP TO INSTALL"
    adrp x0, g_result_cnt
    ldr w20, [x0, :lo12:g_result_cnt]
    cbz w20, .Lsw_none

    add x0, x19, #OFF_STATUS
    adrp x1, str_found_pre
    add x1, x1, :lo12:str_found_pre
    mov w2, #64
    bl asm_strncpy
    mov w0, w20
    add x1, x19, #OFF_NUM
    bl int_to_str
    add x0, x19, #OFF_STATUS
    add x1, x19, #OFF_NUM
    bl asm_strcat
    add x0, x19, #OFF_STATUS
    adrp x1, str_found_post
    add x1, x1, :lo12:str_found_post
    bl asm_strcat
    b .Lsw_done

.Lsw_none:
    add x0, x19, #OFF_STATUS
    adrp x1, str_no_results
    add x1, x1, :lo12:str_no_results
    mov w2, #120
    bl asm_strncpy

.Lsw_done:
    dmb ish
    adrp x0, g_app_state
    str wzr, [x0, :lo12:g_app_state]
    mov x0, #0
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ============================================================================
// Source 1: Aptoide (https://ws75.aptoide.com/api/7/apps/search?query=...&limit=6)
// ============================================================================
query_aptoide:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    add x0, x19, #OFF_URL
    adrp x1, str_url_aptoide
    add x1, x1, :lo12:str_url_aptoide
    mov w2, #256
    bl asm_strncpy
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat
    add x0, x19, #OFF_URL
    adrp x1, str_url_aptoide_end
    add x1, x1, :lo12:str_url_aptoide_end
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP1
    mov w2, #HTTP1_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lap_done

    add x20, x19, #OFF_HTTP1    // cursor
    mov w21, #0                 // per-source count

.Lap_loop:
    cmp w21, #5
    b.ge .Lap_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lap_done

    // Find next app node: "data":{
    mov x0, x20
    adrp x1, pat_data_obj
    add x1, x1, :lo12:pat_data_obj
    bl asm_strstr
    cbz x0, .Lap_done
    add x20, x0, #8

    // Allocate result slot pointer in x22
    bl alloc_result_slot
    cbz x0, .Lap_done
    mov x22, x0

    // Extract "name":"..."
    mov x0, x20
    adrp x1, pat_json_name
    add x1, x1, :lo12:pat_json_name
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #8
    add x1, x22, #RES_TITLE
    mov w2, #63
    bl copy_json_str

    // Extract "vername":"..."
    mov x0, x20
    adrp x1, pat_json_ver
    add x1, x1, :lo12:pat_json_ver
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #11
    add x1, x22, #RES_VER
    mov w2, #23
    bl copy_json_str

    // Extract "path":"https://...apk"
    mov x0, x20
    adrp x1, pat_json_path
    add x1, x1, :lo12:pat_json_path
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #8
    add x1, x22, #RES_URL
    mov w2, #255
    bl copy_json_str
    mov x20, x0                 // advance cursor past URL

    // Verify URL starts with http
    add x0, x22, #RES_URL
    adrp x1, pat_http
    add x1, x1, :lo12:pat_http
    bl asm_strstr
    cbz x0, .Lap_loop

    add x0, x22, #RES_SRC
    adrp x1, src_aptoide
    add x1, x1, :lo12:src_aptoide
    mov w2, #15
    bl asm_strncpy
    str wzr, [x22, #RES_TYPE]   // 0 = direct APK

    bl commit_result_slot
    add w21, w21, #1
    b .Lap_loop

.Lap_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 2: F-Droid (search HTML -> /api/v1/packages/<pkg> -> repo/<pkg>_<ver>.apk)
// ============================================================================
query_fdroid:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    add x0, x19, #OFF_URL
    adrp x1, str_url_fdroid
    add x1, x1, :lo12:str_url_fdroid
    mov w2, #256
    bl asm_strncpy
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP1
    mov w2, #HTTP1_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lfd_done

    add x20, x19, #OFF_HTTP1    // cursor
    mov w21, #0                 // found count

.Lfd_loop:
    cmp w21, #4
    b.ge .Lfd_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lfd_done

    mov x0, x20
    adrp x1, pat_fdroid_pkg
    add x1, x1, :lo12:pat_fdroid_pkg
    bl asm_strstr
    cbz x0, .Lfd_done
    add x0, x0, #10             // skip "/packages/"
    // Copy package name into stack buffer [sp-64]? Use OFF_NUM+... wait: use stack 64B!
    sub sp, sp, #64
    mov x1, sp
    mov w2, #60
    bl copy_token_until_slash_quote
    mov x20, x0                 // advance cursor
    ldrb w0, [sp]
    cbz w0, .Lfd_skip_pop

    // Query F-Droid package API into OFF_HTTP2
    add x0, x19, #OFF_URL
    adrp x1, str_url_fdroid_api
    add x1, x1, :lo12:str_url_fdroid_api
    mov w2, #256
    bl asm_strncpy
    add x0, x19, #OFF_URL
    mov x1, sp
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP2
    mov w2, #HTTP2_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lfd_skip_pop

    bl alloc_result_slot
    cbz x0, .Lfd_skip_pop
    mov x22, x0

    // Title: use package name or <h4 class="package-name"> from HTML
    add x0, x22, #RES_TITLE
    mov x1, sp
    mov w2, #63
    bl asm_strncpy

    // Extract "versionName":"..."
    add x0, x19, #OFF_HTTP2
    adrp x1, pat_fd_vername
    add x1, x1, :lo12:pat_fd_vername
    bl asm_strstr
    cbz x0, .Lfd_skip_pop
    add x0, x0, #15
    add x1, x22, #RES_VER
    mov w2, #23
    bl copy_json_str

    // Extract "versionCode":12345
    add x0, x19, #OFF_HTTP2
    adrp x1, pat_fd_vercode
    add x1, x1, :lo12:pat_fd_vercode
    bl asm_strstr
    cbz x0, .Lfd_skip_pop
    add x0, x0, #14
    add x1, x19, #OFF_NUM
    mov w2, #15
    bl copy_digits
    add x0, x19, #OFF_NUM
    ldrb w0, [x0]
    cbz w0, .Lfd_skip_pop

    // Build URL: https://f-droid.org/repo/<pkg>_<vercode>.apk
    add x0, x22, #RES_URL
    adrp x1, str_url_fdroid_repo
    add x1, x1, :lo12:str_url_fdroid_repo
    mov w2, #255
    bl asm_strncpy
    add x0, x22, #RES_URL
    mov x1, sp
    bl asm_strcat
    add x0, x22, #RES_URL
    adrp x1, str_underscore
    add x1, x1, :lo12:str_underscore
    bl asm_strcat
    add x0, x22, #RES_URL
    add x1, x19, #OFF_NUM
    bl asm_strcat
    add x0, x22, #RES_URL
    adrp x1, str_apk_ext
    add x1, x1, :lo12:str_apk_ext
    bl asm_strcat

    add x0, x22, #RES_SRC
    adrp x1, src_fdroid
    add x1, x1, :lo12:src_fdroid
    mov w2, #15
    bl asm_strncpy
    str wzr, [x22, #RES_TYPE]   // 0 = direct APK

    bl commit_result_slot
    add w21, w21, #1

.Lfd_skip_pop:
    add sp, sp, #64
    b .Lfd_loop

.Lfd_done:
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #64
    ret

// ============================================================================
// Source 3: Uptodown (https://en.uptodown.com/android/search?q=...)
// ============================================================================
query_uptodown:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    add x0, x19, #OFF_URL
    adrp x1, str_url_uptodown
    add x1, x1, :lo12:str_url_uptodown
    mov w2, #256
    bl asm_strncpy
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP1
    mov w2, #HTTP1_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lup_done

    add x20, x19, #OFF_HTTP1
    mov w21, #0

.Lup_loop:
    cmp w21, #4
    b.ge .Lup_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lup_done

    // Look for .en.uptodown.com/android"
    mov x0, x20
    adrp x1, pat_uptodown_href
    add x1, x1, :lo12:pat_uptodown_href
    bl asm_strstr
    cbz x0, .Lup_done
    // Scan backward up to 80 bytes for "https://"
    mov x2, x0
    mov w3, #80
.Lup_back:
    cbz w3, .Lup_advance
    ldrb w4, [x2]
    cmp w4, #'"'
    b.eq .Lup_found_q
    sub x2, x2, #1
    sub w3, w3, #1
    b .Lup_back

.Lup_advance:
    add x20, x0, #16
    b .Lup_loop

.Lup_found_q:
    add x2, x2, #1              // start of URL
    bl alloc_result_slot
    cbz x0, .Lup_done
    mov x22, x0

    mov x0, x2
    add x1, x22, #RES_URL
    mov w2, #240
    bl copy_until_quote
    mov x20, x0

    // Append /download to URL
    add x0, x22, #RES_URL
    adrp x1, str_dl_suffix
    add x1, x1, :lo12:str_dl_suffix
    bl asm_strcat

    // Extract title after next '>'
    mov x0, x20
    adrp x1, pat_gt
    add x1, x1, :lo12:pat_gt
    bl asm_strstr
    cbz x0, .Lup_loop
    add x0, x0, #1
    add x1, x22, #RES_TITLE
    mov w2, #63
    bl copy_html_text
    add x0, x22, #RES_TITLE
    ldrb w0, [x0]
    cbz w0, .Lup_loop

    add x0, x22, #RES_VER
    adrp x1, str_latest
    add x1, x1, :lo12:str_latest
    mov w2, #23
    bl asm_strncpy
    add x0, x22, #RES_SRC
    adrp x1, src_uptodown
    add x1, x1, :lo12:src_uptodown
    mov w2, #15
    bl asm_strncpy
    mov w0, #1                  // 1 = resolve Uptodown /download page
    str w0, [x22, #RES_TYPE]

    bl commit_result_slot
    add w21, w21, #1
    b .Lup_loop

.Lup_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 4: APKMirror (https://www.apkmirror.com/?post_type=app_release&searchtype=apk&s=...)
// ============================================================================
query_apkmirror:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    add x0, x19, #OFF_URL
    adrp x1, str_url_apkmirror
    add x1, x1, :lo12:str_url_apkmirror
    mov w2, #256
    bl asm_strncpy
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP1
    mov w2, #HTTP1_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lam_done

    add x20, x19, #OFF_HTTP1
    mov w21, #0

.Lam_loop:
    cmp w21, #3
    b.ge .Lam_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lam_done

    mov x0, x20
    adrp x1, pat_apkm_href
    add x1, x1, :lo12:pat_apkm_href
    bl asm_strstr
    cbz x0, .Lam_done
    add x20, x0, #18            // past 'class="fontBlack" '

    mov x0, x20
    adrp x1, pat_href
    add x1, x1, :lo12:pat_href
    bl asm_strstr
    cbz x0, .Lam_done
    add x2, x0, #6              // start of /apk/...

    bl alloc_result_slot
    cbz x0, .Lam_done
    mov x22, x0

    add x0, x22, #RES_URL
    adrp x1, str_apkm_base
    add x1, x1, :lo12:str_apkm_base
    mov w2, #64
    bl asm_strncpy
    mov x0, x2
    add x1, x19, #OFF_TEMP
    mov w2, #190
    bl copy_until_quote
    mov x20, x0
    add x0, x22, #RES_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat

    // Extract title after '>'
    mov x0, x20
    adrp x1, pat_gt
    add x1, x1, :lo12:pat_gt
    bl asm_strstr
    cbz x0, .Lam_loop
    add x0, x0, #1
    add x1, x22, #RES_TITLE
    mov w2, #63
    bl copy_html_text
    add x0, x22, #RES_TITLE
    ldrb w0, [x0]
    cbz w0, .Lam_loop

    add x0, x22, #RES_VER
    adrp x1, str_release
    add x1, x1, :lo12:str_release
    mov w2, #23
    bl asm_strncpy
    add x0, x22, #RES_SRC
    adrp x1, src_apkmirror
    add x1, x1, :lo12:src_apkmirror
    mov w2, #15
    bl asm_strncpy
    mov w0, #2                  // 2 = resolve APKMirror page
    str w0, [x22, #RES_TYPE]

    bl commit_result_slot
    add w21, w21, #1
    b .Lam_loop

.Lam_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Background Worker: Resolve (if needed), Download APK, Launch ACTION_VIEW
// ============================================================================
download_worker:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]
    adrp x0, g_sel_idx
    ldr w20, [x0, :lo12:g_sel_idx]

    mov w1, #RES_STRIDE
    mul w0, w20, w1
    add x21, x19, #OFF_RESULTS
    add x21, x21, x0            // x21 = selected result slot

    // Copy URL to OFF_URL
    add x0, x19, #OFF_URL
    add x1, x21, #RES_URL
    mov w2, #510
    bl asm_strncpy

    ldr w22, [x21, #RES_TYPE]
    cbz w22, .Ldl_start         // Direct APK URL!

    // Resolve Uptodown or APKMirror HTML page
    add x0, x19, #OFF_STATUS
    adrp x1, str_resolving
    add x1, x1, :lo12:str_resolving
    mov w2, #120
    bl asm_strncpy

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP2
    mov w2, #HTTP2_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Ldl_fail

    // Scan for direct dw.uptodown.com or data-url or download.php
    cmp w22, #1
    b.ne .Lres_apkm

    add x0, x19, #OFF_HTTP2
    adrp x1, pat_dw_uptodown
    add x1, x1, :lo12:pat_dw_uptodown
    bl asm_strstr
    cbnz x0, .Lres_copy_url

    add x0, x19, #OFF_HTTP2
    adrp x1, pat_data_url
    add x1, x1, :lo12:pat_data_url
    bl asm_strstr
    cbz x0, .Ldl_fail
    add x2, x0, #10
    add x0, x19, #OFF_URL
    adrp x1, str_dw_prefix
    add x1, x1, :lo12:str_dw_prefix
    mov w2, #64
    bl asm_strncpy
    add x0, x2, #0
    add x1, x19, #OFF_TEMP
    mov w2, #250
    bl copy_until_quote
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat
    b .Ldl_start

.Lres_copy_url:
    add x1, x19, #OFF_URL
    mov w2, #510
    bl copy_until_quote
    b .Ldl_start

.Lres_apkm:
    add x0, x19, #OFF_HTTP2
    adrp x1, pat_apkm_dlbtn
    add x1, x1, :lo12:pat_apkm_dlbtn
    bl asm_strstr
    cbz x0, .Ldl_fail
    adrp x1, pat_href
    add x1, x1, :lo12:pat_href
    bl asm_strstr
    cbz x0, .Ldl_fail
    add x0, x0, #6
    add x1, x19, #OFF_TEMP
    mov w2, #250
    bl copy_until_quote
    add x0, x19, #OFF_URL
    adrp x1, str_apkm_base
    add x1, x1, :lo12:str_apkm_base
    mov w2, #64
    bl asm_strncpy
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat

.Ldl_start:
    add x0, x19, #OFF_STATUS
    adrp x1, str_downloading
    add x1, x1, :lo12:str_downloading
    mov w2, #120
    bl asm_strncpy

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_DEST
    adrp x2, g_dl_pct
    add x2, x2, :lo12:g_dl_pct
    adrp x3, g_dl_kb
    add x3, x3, :lo12:g_dl_kb
    adrp x4, g_tot_kb
    add x4, x4, :lo12:g_tot_kb
    bl jni_download_file
    cbnz w0, .Ldl_fail

    // Launch native Android Installer Intent (ACTION_VIEW)
    add x0, x19, #OFF_STATUS
    adrp x1, str_installing
    add x1, x1, :lo12:str_installing
    mov w2, #120
    bl asm_strncpy

    add x0, x19, #OFF_DEST
    bl jni_install_apk
    cbnz w0, .Ldl_fail
    b .Ldl_done

.Ldl_fail:
    add x0, x19, #OFF_STATUS
    adrp x1, str_dl_err
    add x1, x1, :lo12:str_dl_err
    mov w2, #120
    bl asm_strncpy

.Ldl_done:
    dmb ish
    adrp x0, g_app_state
    str wzr, [x0, :lo12:g_app_state]
    mov x0, #0
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Procedural Framebuffer Renderer (ANativeWindow_Buffer)
// ============================================================================
render_frame:
    stp x29, x30, [sp, #-112]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]

    adrp x0, g_window
    ldr x19, [x0, :lo12:g_window]
    cbz x19, .Lrf_ret

    // Lock ANativeWindow_Buffer (64 bytes on stack: sp+96? Use sub sp,#64!)
    sub sp, sp, #64
    mov x0, x19
    mov x1, sp
    mov x2, #0
    bl ANativeWindow_lock
    cbnz w0, .Lrf_unlock_skip

    ldr w20, [sp, #0]           // w20 = buf.width
    ldr w21, [sp, #4]           // w21 = buf.height
    ldr w22, [sp, #8]           // w22 = buf.stride
    ldr w0,  [sp, #12]          // w0  = buf.format
    ldr x23, [sp, #16]          // x23 = buf.bits
    cbz x23, .Lrf_unlock
    cmp w0, #4                  // Never overflow 16-bit RGB_565 buffers
    b.eq .Lrf_unlock

    adrp x0, g_buf_w
    str w20, [x0, :lo12:g_buf_w]
    adrp x0, g_buf_h
    str w21, [x0, :lo12:g_buf_h]

    adrp x0, g_frame
    ldr w24, [x0, :lo12:g_frame]
    add w1, w24, #1
    str w1, [x0, :lo12:g_frame] // w24 = frame tick

    adrp x0, g_heap
    ldr x25, [x0, :lo12:g_heap] // x25 = g_heap

    // ------------------------------------------------------------------------
    // 1. Procedural Demoscene Bitwise Background (XOR plasma + scanlines)
    // ------------------------------------------------------------------------
    mov w10, #0                 // y = 0
.Lbg_y:
    cmp w10, w21
    b.ge .Lbg_done
    mul w11, w10, w22           // row_off = y * stride
    add x12, x23, x11, lsl #2   // row_ptr
    and w13, w10, #1            // scanline bit
    mov w14, #0                 // x = 0
.Lbg_x:
    cmp w14, w20
    b.ge .Lbg_next_y
    // Bitwise procedural color: R, G, B from (x+t)^(y-t)
    add w0, w14, w24
    sub w1, w10, w24, lsr #1
    eor w2, w0, w1
    and w3, w2, #0x1F           // 0..31 plasma ripple
    add w4, w3, #8              // B = 8..39
    lsr w5, w3, #1
    add w5, w5, #4              // G = 4..19
    lsr w6, w3, #2
    add w6, w6, #2              // R = 2..9
    cbz w13, .Lbg_noscan
    sub w4, w4, #4
    sub w5, w5, #2
.Lbg_noscan:
    // Pack RGBA_8888 (LE: 0xAABBGGRR)
    movz w7, #0xFF00, lsl #16
    orr w7, w7, w4, lsl #16
    orr w7, w7, w5, lsl #8
    orr w7, w7, w6
    str w7, [x12, x14, lsl #2]
    add w14, w14, #1
    b .Lbg_x
.Lbg_next_y:
    add w10, w10, #1
    b .Lbg_y
.Lbg_done:

    // ------------------------------------------------------------------------
    // 2. Procedural Header Bar (y = 0..27) with cyan-violet gradient
    // ------------------------------------------------------------------------
    mov w10, #0
.Lhdr_y:
    cmp w10, #28
    b.ge .Lhdr_done
    mul w11, w10, w22
    add x12, x23, x11, lsl #2
    mov w14, #0
.Lhdr_x:
    cmp w14, w20
    b.ge .Lhdr_ny
    // R = (x >> 2) & 0x7F, G = 40 + (y << 1), B = 120 + (x >> 2)
    lsr w4, w14, #2
    and w4, w4, #0x7F
    add w5, w10, #20
    lsl w5, w5, #1
    add w6, w4, #100
    movz w7, #0xFF00, lsl #16
    orr w7, w7, w6, lsl #16
    orr w7, w7, w5, lsl #8
    orr w7, w7, w4
    str w7, [x12, x14, lsl #2]
    add w14, w14, #1
    b .Lhdr_x
.Lhdr_ny:
    add w10, w10, #1
    b .Lhdr_y
.Lhdr_done:

    // Bottom 2px neon accent line on header (y = 26..27)
    mov w0, #0
    mov w1, #26
    mov w2, w20
    mov w3, #2
    movz w4, #0xFFF0, lsl #16
    movk w4, #0xEA00            // Cyan neon (ABGR: 0xFFFFEA00 -> R=00, G=EA, B=FF)
    bl rf_fill_rect

    // Title text: "NANO APK FINDER" + "ARM64"
    mov w0, #10
    mov w1, #10
    adrp x2, str_title
    add x2, x2, :lo12:str_title
    mov w3, #-1                 // White 0xFFFFFFFF
    mov w4, #24
    bl rf_draw_text

    sub w0, w20, #50
    mov w1, #10
    adrp x2, str_arch
    add x2, x2, :lo12:str_arch
    movz w3, #0xFF80, lsl #16
    movk w3, #0xFF80            // Bright mint/cyan
    mov w4, #8
    bl rf_draw_text

    // ------------------------------------------------------------------------
    // 3. Search Box (x=8..282, y=33..59) & [GO] Button (x=288..352, y=33..59)
    // ------------------------------------------------------------------------
    // Outer border (pulsing cyan if keyboard active)
    mov w0, #8
    mov w1, #33
    mov w2, #274
    mov w3, #26
    movz w4, #0xFF80, lsl #16
    movk w4, #0x4020
    adrp x5, g_kb_active
    ldr w5, [x5, :lo12:g_kb_active]
    cbz w5, .Lsb_col
    movz w4, #0xFFFF, lsl #16
    movk w4, #0xE000
.Lsb_col:
    bl rf_fill_rect

    mov w0, #10
    mov w1, #35
    mov w2, #270
    mov w3, #22
    movz w4, #0xFF20, lsl #16
    movk w4, #0x1008            // Dark navy interior
    bl rf_fill_rect

    // Query text or placeholder
    adrp x0, g_query_len
    ldr w0, [x0, :lo12:g_query_len]
    cbz w0, .Lsb_placeholder
    mov w0, #14
    mov w1, #42
    add x2, x25, #OFF_QUERY
    mov w3, #-1
    mov w4, #32
    bl rf_draw_text
    b .Lsb_cursor

.Lsb_placeholder:
    mov w0, #14
    mov w1, #42
    adrp x2, str_hint
    add x2, x2, :lo12:str_hint
    movz w3, #0xFF90, lsl #16
    movk w3, #0x7060
    mov w4, #32
    bl rf_draw_text

.Lsb_cursor:
    // Blinking cursor '_' every 16 frames
    tst w24, #16
    b.eq .Lgo_btn
    adrp x0, g_query_len
    ldr w0, [x0, :lo12:g_query_len]
    lsl w0, w0, #3
    add w0, w0, #14
    cmp w0, #270
    b.ge .Lgo_btn
    mov w1, #50
    mov w2, #7
    mov w3, #2
    movz w4, #0xFFFF, lsl #16
    movk w4, #0xE000
    bl rf_fill_rect

.Lgo_btn:
    // [GO] button
    mov w0, #288
    mov w1, #33
    mov w2, #64
    mov w3, #26
    movz w4, #0xFF40, lsl #16
    movk w4, #0xC000            // Emerald green
    adrp x5, g_app_state
    ldr w5, [x5, :lo12:g_app_state]
    cbz w5, .Lgo_col
    movz w4, #0xFF40, lsl #16
    movk w4, #0x90D0            // Amber when busy
.Lgo_col:
    bl rf_fill_rect

    mov w0, #304
    mov w1, #42
    adrp x2, str_go
    add x2, x2, :lo12:str_go
    movz w3, #0xFF10, lsl #16
    movk w3, #0x1008
    mov w4, #6
    bl rf_draw_text

    // ------------------------------------------------------------------------
    // 4. Status Strip (y = 66..78)
    // ------------------------------------------------------------------------
    mov w0, #10
    mov w1, #67
    add x2, x25, #OFF_STATUS
    movz w3, #0xFFE0, lsl #16
    movk w3, #0xF080
    mov w4, #42
    bl rf_draw_text

    // ------------------------------------------------------------------------
    // 5. Results List Cards (y = 84 .. buf_h - 46)
    // ------------------------------------------------------------------------
    adrp x0, g_result_cnt
    ldr w26, [x0, :lo12:g_result_cnt]
    adrp x0, g_scroll_y
    ldr w27, [x0, :lo12:g_scroll_y]
    sub w28, w21, #46           // list bottom clip

    mov w10, #0                 // i = 0
.Lcard_loop:
    cmp w10, w26
    b.ge .Lcards_done

    mov w0, #44
    mul w11, w10, w0
    add w11, w11, #84
    sub w11, w11, w27           // card_y = 84 + i*44 - scroll_y

    add w12, w11, #40
    cmp w12, #84
    b.lt .Lcard_next
    cmp w11, w28
    b.ge .Lcards_done

    // Save loop index & card_y on stack
    stp x10, x11, [sp, #-16]!

    // Card background
    mov w0, #8
    mov w1, w11
    mov w2, #344
    mov w3, #40
    movz w4, #0xFF34, lsl #16
    movk w4, #0x2014
    bl rf_fill_rect

    // Left neon accent stripe colored procedurally by index
    mov w0, #8
    mov w1, w11
    mov w2, #4
    mov w3, #40
    and w4, w10, #3
    adrp x5, pal_sources
    add x5, x5, :lo12:pal_sources
    ldr w4, [x5, x4, lsl #2]
    bl rf_fill_rect

    // Result slot pointer -> x12
    mov w0, #RES_STRIDE
    mul w0, w10, w0
    add x12, x25, #OFF_RESULTS
    add x12, x12, x0
    stp x12, xzr, [sp, #-16]!

    // Draw App Title
    mov w0, #18
    add w1, w11, #7
    add x2, x12, #RES_TITLE
    mov w3, #-1
    mov w4, #36
    bl rf_draw_text

    // Draw "[SOURCE]" + " v<version>"
    ldr x12, [sp]
    ldr x11, [sp, #24]
    mov w0, #18
    add w1, w11, #23
    add x2, x12, #RES_SRC
    movz w3, #0xFFA0, lsl #16
    movk w3, #0xE860
    mov w4, #10
    bl rf_draw_text

    ldr x12, [sp], #16
    ldr x11, [sp, #8]
    mov w0, #108
    add w1, w11, #23
    add x2, x12, #RES_VER
    movz w3, #0xFFC0, lsl #16
    movk w3, #0xB0A0
    mov w4, #20
    bl rf_draw_text

    // Draw Procedural Download Icon (x=324, y=card_y+10)
    ldr x11, [sp, #8]
    mov w0, #324
    add w1, w11, #10
    movz w2, #0xFF80, lsl #16
    movk w2, #0xFF40
    bl rf_draw_dl_icon

    ldp x10, x11, [sp], #16
.Lcard_next:
    add w10, w10, #1
    b .Lcard_loop
.Lcards_done:

    // ------------------------------------------------------------------------
    // 6. Bottom Bar: Procedural Progress Bar or [CLR] + Sources Legend
    // ------------------------------------------------------------------------
    sub w11, w21, #44
    mov w0, #0
    mov w1, w11
    mov w2, w20
    mov w3, #44
    movz w4, #0xFF1A, lsl #16
    movk w4, #0x1008
    bl rf_fill_rect

    adrp x0, g_app_state
    ldr w0, [x0, :lo12:g_app_state]
    cmp w0, #STATE_DOWNLOADING
    b.eq .Ldraw_prog

    // Idle / Searching bottom bar: legend + [CLR] button
    mov w0, #10
    sub w1, w21, #26
    adrp x2, str_sources
    add x2, x2, :lo12:str_sources
    movz w3, #0xFFB0, lsl #16
    movk w3, #0x8070
    mov w4, #34
    bl rf_draw_text

    mov w0, #296
    sub w1, w21, #34
    mov w2, #56
    mov w3, #24
    movz w4, #0xFF50, lsl #16
    movk w4, #0x3080            // Crimson/magenta [CLR]
    bl rf_fill_rect

    mov w0, #312
    sub w1, w21, #26
    adrp x2, str_clr
    add x2, x2, :lo12:str_clr
    mov w3, #-1
    mov w4, #4
    bl rf_draw_text
    b .Lrf_unlock

.Ldraw_prog:
    // Progress track (x=10..350, y=buf_h-34..buf_h-14)
    mov w0, #10
    sub w1, w21, #34
    mov w2, #340
    mov w3, #20
    movz w4, #0xFF38, lsl #16
    movk w4, #0x2418
    bl rf_fill_rect

    // Progress fill width = (pct * 336) / 100
    adrp x0, g_dl_pct
    ldr w26, [x0, :lo12:g_dl_pct]
    mov w0, #336
    mul w27, w26, w0
    mov w0, #100
    udiv w27, w27, w0           // fill_w

    // Animated diagonal barber-pole procedural fill!
    sub w11, w21, #32           // y0
    add w12, w11, #16           // y1
.Lpb_y:
    cmp w11, w12
    b.ge .Lpb_txt
    mul w0, w11, w22
    add x1, x23, x0, lsl #2
    add x1, x1, #48             // x start = 12 px (12 * 4 bytes)
    mov w14, #0
.Lpb_x:
    cmp w14, w27
    b.ge .Lpb_ny
    add w3, w14, w11
    add w3, w3, w24             // (x + y + frame) diagonal stripe
    tst w3, #8
    movz w4, #0xFF60, lsl #16
    movk w4, #0xFF20
    movz w5, #0xFF30, lsl #16
    movk w5, #0xB010
    csel w4, w4, w5, eq
    str w4, [x1, x14, lsl #2]
    add w14, w14, #1
    b .Lpb_x
.Lpb_ny:
    add w11, w11, #1
    b .Lpb_y

.Lpb_txt:
    // Print "<pct>% (<dl> KB)" inside progress bar
    mov w0, w26
    add x1, x25, #OFF_NUM
    bl int_to_str
    add x0, x25, #OFF_NUM
    adrp x1, str_pct_kb
    add x1, x1, :lo12:str_pct_kb
    bl asm_strcat
    mov w0, #140
    sub w1, w21, #28
    add x2, x25, #OFF_NUM
    mov w3, #-1
    mov w4, #16
    bl rf_draw_text

.Lrf_unlock:
    mov x0, x19
    bl ANativeWindow_unlockAndPost

.Lrf_unlock_skip:
    add sp, sp, #64

.Lrf_ret:
    ldp x27, x28, [sp, #80]
    ldp x25, x26, [sp, #64]
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #112
    ret

// ============================================================================
// Procedural Drawing Primitives (read frame state from x20=w, x21=h, x22=stride, x23=bits)
// ============================================================================

// rf_fill_rect(w0=x, w1=y, w2=rw, w3=rh, w4=color)
rf_fill_rect:
    cmp w0, w20
    b.ge .Lfr_ret
    cmp w1, w21
    b.ge .Lfr_ret
    add w5, w0, w2              // x1
    add w6, w1, w3              // y1
    cmp w5, #0
    b.le .Lfr_ret
    cmp w6, #0
    b.le .Lfr_ret
    cmp w0, #0
    csel w0, wzr, w0, lt
    cmp w1, #0
    csel w1, wzr, w1, lt
    cmp w5, w20
    csel w5, w20, w5, gt
    cmp w6, w21
    csel w6, w21, w6, gt

.Lfr_y:
    cmp w1, w6
    b.ge .Lfr_ret
    mul w7, w1, w22
    add x8, x23, x7, lsl #2
    mov w9, w0
.Lfr_x:
    cmp w9, w5
    b.ge .Lfr_ny
    str w4, [x8, x9, lsl #2]
    add w9, w9, #1
    b .Lfr_x
.Lfr_ny:
    add w1, w1, #1
    b .Lfr_y
.Lfr_ret:
    ret

// rf_draw_char(w0=x, w1=y, w2=ch, w3=color)
rf_draw_char:
    cmp w2, #0x20
    b.lt .Ldc_space
    cmp w2, #0x7E
    b.gt .Ldc_space
    sub w2, w2, #0x20
    b .Ldc_lookup
.Ldc_space:
    mov w2, #0
.Ldc_lookup:
    adrp x4, font8x8
    add x4, x4, :lo12:font8x8
    add x4, x4, x2, lsl #3      // glyph ptr (8 bytes per char)

    mov w5, #0                  // row = 0..7
.Ldc_row:
    cmp w5, #8
    b.ge .Ldc_ret
    add w6, w1, w5              // py
    cmp w6, #0
    b.lt .Ldc_next_row
    cmp w6, w21
    b.ge .Ldc_ret

    ldrb w7, [x4, x5]           // row byte
    cbz w7, .Ldc_next_row
    mul w8, w6, w22
    add x9, x23, x8, lsl #2

    mov w10, #0                 // col = 0..7
.Ldc_col:
    cmp w10, #8
    b.ge .Ldc_next_row
    mov w11, #0x80
    lsr w11, w11, w10
    tst w7, w11
    b.eq .Ldc_next_col
    add w12, w0, w10            // px
    cmp w12, #0
    b.lt .Ldc_next_col
    cmp w12, w20
    b.ge .Ldc_next_col
    str w3, [x9, x12, lsl #2]
.Ldc_next_col:
    add w10, w10, #1
    b .Ldc_col
.Ldc_next_row:
    add w5, w5, #1
    b .Ldc_row
.Ldc_ret:
    ret

// rf_draw_text(w0=x, w1=y, x2=str, w3=color, w4=max_chars)
rf_draw_text:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    mov w19, w0                 // x
    mov w13, w1                 // y
    mov x14, x2                 // str
    mov w15, w3                 // color
    mov w16, w4                 // max_chars
    mov w17, #0                 // count
.Ldt_loop:
    cmp w17, w16
    b.ge .Ldt_done
    ldrb w2, [x14, x17]
    cbz w2, .Ldt_done
    mov w0, w19
    mov w1, w13
    mov w3, w15
    // Save x13..x17 across rf_draw_char? rf_draw_char does NOT modify x13..x17!
    bl rf_draw_char
    add w19, w19, #8
    add w17, w17, #1
    b .Ldt_loop
.Ldt_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// rf_draw_dl_icon(w0=x, w1=y, w2=color) — 18x18 mathematical download icon
rf_draw_dl_icon:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov w19, w0
    mov w13, w1
    mov w14, w2

    // Vertical shaft (x+7, y+2, w=4, h=8)
    add w0, w19, #7
    add w1, w13, #2
    mov w2, #4
    mov w3, #8
    mov w4, w14
    bl rf_fill_rect
    // Arrowhead row 1 (x+4, y+8, w=10, h=2)
    add w0, w19, #4
    add w1, w13, #8
    mov w2, #10
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    // Arrowhead row 2 (x+6, y+10, w=6, h=2)
    add w0, w19, #6
    add w1, w13, #10
    mov w2, #6
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    // Arrowhead tip (x+8, y+12, w=2, h=2)
    add w0, w19, #8
    add w1, w13, #12
    mov w2, #2
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    // Tray bottom (x+2, y+15, w=14, h=2)
    add w0, w19, #2
    add w1, w13, #15
    mov w2, #14
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    // Tray left/right ticks
    add w0, w19, #2
    add w1, w13, #12
    mov w2, #2
    mov w3, #3
    mov w4, w14
    bl rf_fill_rect
    add w0, w19, #14
    add w1, w13, #12
    mov w2, #2
    mov w3, #3
    mov w4, w14
    bl rf_fill_rect

    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ============================================================================
// Result Slot & String/Parser Helpers in ARM64 Assembly
// ============================================================================
alloc_result_slot:
    adrp x0, g_result_cnt
    ldr w1, [x0, :lo12:g_result_cnt]
    cmp w1, #MAX_RESULTS
    b.ge .Lars_full
    adrp x2, g_heap
    ldr x2, [x2, :lo12:g_heap]
    add x2, x2, #OFF_RESULTS
    mov w3, #RES_STRIDE
    mul w1, w1, w3
    add x0, x2, x1
    // Zero-init 384 bytes
    mov w4, #0
.Lars_z:
    cmp w4, #RES_STRIDE
    b.ge .Lars_ret
    str xzr, [x0, x4]
    add w4, w4, #8
    b .Lars_z
.Lars_full:
    mov x0, #0
.Lars_ret:
    ret

commit_result_slot:
    adrp x0, g_result_cnt
    ldr w1, [x0, :lo12:g_result_cnt]
    cmp w1, #MAX_RESULTS
    b.ge .Lcrs_ret
    add w1, w1, #1
    dmb ish
    str w1, [x0, :lo12:g_result_cnt]
.Lcrs_ret:
    ret

// asm_strncpy(x0=dst, x1=src, w2=maxlen)
asm_strncpy:
    cbz w2, .Lncpy_ret
    mov w3, #0
.Lncpy_l:
    cmp w3, w2
    b.ge .Lncpy_nul
    ldrb w4, [x1, x3]
    strb w4, [x0, x3]
    cbz w4, .Lncpy_ret
    add w3, w3, #1
    b .Lncpy_l
.Lncpy_nul:
    sub w3, w2, #1
    strb wzr, [x0, x3]
.Lncpy_ret:
    ret

// asm_strcat(x0=dst, x1=src)
asm_strcat:
    mov w2, #0
.Lcat_end:
    ldrb w3, [x0, x2]
    cbz w3, .Lcat_cp
    add w2, w2, #1
    b .Lcat_end
.Lcat_cp:
    ldrb w3, [x1], #1
    strb w3, [x0, x2]
    cbz w3, .Lcat_ret
    add w2, w2, #1
    b .Lcat_cp
.Lcat_ret:
    ret

// asm_strstr(x0=haystack, x1=needle) -> x0 = match ptr or 0
asm_strstr:
    ldrb w2, [x1]
    cbz w2, .Lss_ret
.Lss_outer:
    ldrb w3, [x0]
    cbz w3, .Lss_none
    cmp w3, w2
    b.ne .Lss_next
    mov x4, x0
    mov x5, x1
.Lss_inner:
    ldrb w6, [x5], #1
    cbz w6, .Lss_ret
    ldrb w7, [x4], #1
    cbz w7, .Lss_none
    cmp w6, w7
    b.eq .Lss_inner
.Lss_next:
    add x0, x0, #1
    b .Lss_outer
.Lss_none:
    mov x0, #0
.Lss_ret:
    ret

// copy_json_str(x0=src, x1=dst, w2=max) -> returns updated src ptr past '"'
copy_json_str:
    mov w3, #0
.Lcj_l:
    ldrb w4, [x0], #1
    cbz w4, .Lcj_end
    cmp w4, #'"'
    b.eq .Lcj_end
    cmp w4, #'\\'
    b.ne .Lcj_store
    ldrb w4, [x0], #1
    cbz w4, .Lcj_end
.Lcj_store:
    cmp w3, w2
    b.ge .Lcj_l
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lcj_l
.Lcj_end:
    strb wzr, [x1, x3]
    ret

copy_until_quote:
    mov w3, #0
.Lcq_l:
    ldrb w4, [x0], #1
    cbz w4, .Lcq_end
    cmp w4, #'"'
    b.eq .Lcq_end
    cmp w4, #'\''
    b.eq .Lcq_end
    cmp w3, w2
    b.ge .Lcq_l
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lcq_l
.Lcq_end:
    strb wzr, [x1, x3]
    ret

copy_token_until_slash_quote:
    mov w3, #0
.Lct_l:
    ldrb w4, [x0], #1
    cbz w4, .Lct_end
    cmp w4, #'/'
    b.eq .Lct_end
    cmp w4, #'"'
    b.eq .Lct_end
    cmp w4, #'?'
    b.eq .Lct_end
    cmp w4, #'<'
    b.eq .Lct_end
    cmp w4, #'>'
    b.eq .Lct_end
    cmp w4, #' '
    b.eq .Lct_end
    cmp w3, w2
    b.ge .Lct_l
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lct_l
.Lct_end:
    strb wzr, [x1, x3]
    ret

copy_digits:
    mov w3, #0
.Lcd_skip:
    ldrb w4, [x0]
    cmp w4, #' '
    b.eq .Lcd_adv
    b .Lcd_l
.Lcd_adv:
    add x0, x0, #1
    b .Lcd_skip
.Lcd_l:
    ldrb w4, [x0], #1
    cmp w4, #'0'
    b.lt .Lcd_end
    cmp w4, #'9'
    b.gt .Lcd_end
    cmp w3, w2
    b.ge .Lcd_end
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lcd_l
.Lcd_end:
    strb wzr, [x1, x3]
    ret

copy_html_text:
    mov w3, #0
.Lch_l:
    ldrb w4, [x0], #1
    cbz w4, .Lch_end
    cmp w4, #'<'
    b.eq .Lch_end
    cmp w4, #'\n'
    b.eq .Lch_l
    cmp w4, #'\r'
    b.eq .Lch_l
    cmp w4, #'\t'
    b.eq .Lch_l
    cmp w4, #' '
    b.ne .Lch_put
    cbz w3, .Lch_l              // trim leading spaces
.Lch_put:
    cmp w3, w2
    b.ge .Lch_l
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lch_l
.Lch_end:
    strb wzr, [x1, x3]
    ret

// url_encode(x0=src, x1=dst)
url_encode:
    mov w2, #0
.Lue_l:
    ldrb w3, [x0], #1
    cbz w3, .Lue_end
    cmp w3, #' '
    b.ne .Lue_put
    mov w3, #'+'
.Lue_put:
    strb w3, [x1, x2]
    add w2, w2, #1
    cmp w2, #250
    b.lt .Lue_l
.Lue_end:
    strb wzr, [x1, x2]
    ret

// int_to_str(w0=val, x1=dst)
int_to_str:
    sub sp, sp, #32
    mov w2, #0
    mov w3, #10
.Lits_div:
    udiv w4, w0, w3
    msub w5, w4, w3, w0
    add w5, w5, #'0'
    strb w5, [sp, x2]
    add w2, w2, #1
    mov w0, w4
    cbnz w0, .Lits_div
    mov w6, #0
.Lits_rev:
    sub w2, w2, #1
    ldrb w5, [sp, x2]
    strb w5, [x1, x6]
    add w6, w6, #1
    cbnz w2, .Lits_rev
    strb wzr, [x1, x6]
    add sp, sp, #32
    ret

// ============================================================================
// Read-Only Data: Strings, Patterns & 760-byte Packed 8x8 ASCII Bitmap Font
// ============================================================================
.section .rodata
.align 2

pal_sources:
    .word 0xFF40D000            // Cyan/Green
    .word 0xFFFF9020            // Blue/Azure
    .word 0xFF20A0FF            // Orange
    .word 0xFFE050E0            // Violet

str_title:          .asciz "NANO APK FINDER"
str_arch:           .asciz "ARM64"
str_hint:           .asciz "Tap here & type app name..."
str_go:             .asciz "GO"
str_clr:            .asciz "CLR"
str_sources:        .asciz "APTOIDE | FDROID | UPTO | APKM"
str_ready:          .asciz "TAP SEARCH BAR TO TYPE QUERY"
str_srch_aptoide:   .asciz "SEARCHING APTOIDE API..."
str_srch_fdroid:    .asciz "SEARCHING F-DROID REPO..."
str_srch_uptodown:  .asciz "SEARCHING UPTODOWN..."
str_srch_apkmirror: .asciz "SEARCHING APKMIRROR..."
str_found_pre:      .asciz "FOUND "
str_found_post:     .asciz " APKS - TAP TO INSTALL"
str_no_results:     .asciz "NO APKS FOUND (CHECK NETWORK)"
str_resolving:      .asciz "RESOLVING DIRECT APK URL..."
str_downloading:    .asciz "DOWNLOADING APK..."
str_installing:     .asciz "LAUNCHING ANDROID INSTALLER..."
str_dl_err:         .asciz "DOWNLOAD/INSTALL ERROR"
str_pct_kb:         .asciz "% DL"
str_apk_suffix:     .asciz "/nano_dl.apk"
str_underscore:     .asciz "_"
str_apk_ext:        .asciz ".apk"
str_dl_suffix:      .asciz "/download"
str_latest:         .asciz "latest"
str_release:        .asciz "release"

src_aptoide:        .asciz "[APTOIDE]"
src_fdroid:         .asciz "[F-DROID]"
src_uptodown:       .asciz "[UPTO]"
src_apkmirror:      .asciz "[APKM]"

str_url_aptoide:    .asciz "https://ws75.aptoide.com/api/7/apps/search?query="
str_url_aptoide_end:.asciz "&limit=6"
str_url_fdroid:     .asciz "https://search.f-droid.org/?q="
str_url_fdroid_api: .asciz "https://f-droid.org/api/v1/packages/"
str_url_fdroid_repo:.asciz "https://f-droid.org/repo/"
str_url_uptodown:   .asciz "https://en.uptodown.com/android/search?q="
str_url_apkmirror:  .asciz "https://www.apkmirror.com/?post_type=app_release&searchtype=apk&s="
str_apkm_base:      .asciz "https://www.apkmirror.com"
str_dw_prefix:      .asciz "https://dw.uptodown.com/dwn/"

pat_data_obj:       .asciz "\"data\":{"
pat_json_name:      .asciz "\"name\":\""
pat_json_ver:       .asciz "\"vername\":\""
pat_json_path:      .asciz "\"path\":\""
pat_http:           .asciz "http"
pat_fdroid_pkg:     .asciz "/packages/"
pat_fd_vername:     .asciz "\"versionName\":\""
pat_fd_vercode:     .asciz "\"versionCode\":"
pat_uptodown_href:  .asciz ".en.uptodown.com/android\""
pat_apkm_href:      .asciz "class=\"fontBlack\""
pat_href:           .asciz "href=\""
pat_gt:             .asciz ">"
pat_dw_uptodown:    .asciz "https://dw.uptodown.com/"
pat_data_url:       .asciz "data-url=\""
pat_apkm_dlbtn:     .asciz "downloadButton"

// ----------------------------------------------------------------------------
// 8x8 Monochrome Bitmap Font (ASCII 0x20..0x7E = 95 glyphs * 8 bytes = 760 B)
// ----------------------------------------------------------------------------
font8x8:
    .byte 0x00,0x00,0x00,0x00,0x00,0x00,0x00,0x00 // ' ' 0x20
    .byte 0x18,0x18,0x18,0x18,0x18,0x00,0x18,0x00 // '!' 0x21
    .byte 0x6C,0x6C,0x24,0x00,0x00,0x00,0x00,0x00 // '"' 0x22
    .byte 0x24,0x7E,0x24,0x24,0x7E,0x24,0x00,0x00 // '#' 0x23
    .byte 0x18,0x3E,0x50,0x3C,0x12,0x7C,0x18,0x00 // '$' 0x24
    .byte 0x62,0x64,0x08,0x10,0x26,0x46,0x00,0x00 // '%' 0x25
    .byte 0x30,0x48,0x30,0x56,0x48,0x36,0x00,0x00 // '&' 0x26
    .byte 0x18,0x18,0x10,0x00,0x00,0x00,0x00,0x00 // '\'' 0x27
    .byte 0x0C,0x18,0x30,0x30,0x30,0x18,0x0C,0x00 // '(' 0x28
    .byte 0x30,0x18,0x0C,0x0C,0x0C,0x18,0x30,0x00 // ')' 0x29
    .byte 0x00,0x44,0x28,0xFE,0x28,0x44,0x00,0x00 // '*' 0x2A
    .byte 0x00,0x18,0x18,0x7E,0x18,0x18,0x00,0x00 // '+' 0x2B
    .byte 0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x30 // ',' 0x2C
    .byte 0x00,0x00,0x00,0x7E,0x00,0x00,0x00,0x00 // '-' 0x2D
    .byte 0x00,0x00,0x00,0x00,0x00,0x18,0x18,0x00 // '.' 0x2E
    .byte 0x04,0x08,0x10,0x20,0x40,0x80,0x00,0x00 // '/' 0x2F
    .byte 0x3C,0x66,0x6E,0x76,0x66,0x3C,0x00,0x00 // '0' 0x30
    .byte 0x18,0x38,0x18,0x18,0x18,0x7E,0x00,0x00 // '1' 0x31
    .byte 0x3C,0x66,0x0C,0x18,0x30,0x7E,0x00,0x00 // '2' 0x32
    .byte 0x3C,0x66,0x1C,0x06,0x66,0x3C,0x00,0x00 // '3' 0x33
    .byte 0x0C,0x1C,0x3C,0x6C,0x7E,0x0C,0x00,0x00 // '4' 0x34
    .byte 0x7E,0x60,0x7C,0x06,0x66,0x3C,0x00,0x00 // '5' 0x35
    .byte 0x3C,0x60,0x7C,0x66,0x66,0x3C,0x00,0x00 // '6' 0x36
    .byte 0x7E,0x06,0x0C,0x18,0x30,0x30,0x00,0x00 // '7' 0x37
    .byte 0x3C,0x66,0x3C,0x66,0x66,0x3C,0x00,0x00 // '8' 0x38
    .byte 0x3C,0x66,0x66,0x3E,0x06,0x3C,0x00,0x00 // '9' 0x39
    .byte 0x00,0x18,0x18,0x00,0x18,0x18,0x00,0x00 // ':' 0x3A
    .byte 0x00,0x18,0x18,0x00,0x18,0x18,0x30,0x00 // ';' 0x3B
    .byte 0x0C,0x18,0x30,0x60,0x30,0x18,0x0C,0x00 // '<' 0x3C
    .byte 0x00,0x00,0x7E,0x00,0x7E,0x00,0x00,0x00 // '=' 0x3D
    .byte 0x30,0x18,0x0C,0x06,0x0C,0x18,0x30,0x00 // '>' 0x3E
    .byte 0x3C,0x66,0x0C,0x18,0x18,0x00,0x18,0x00 // '?' 0x3F
    .byte 0x3C,0x66,0x6E,0x6A,0x60,0x3C,0x00,0x00 // '@' 0x40
    .byte 0x18,0x3C,0x66,0x7E,0x66,0x66,0x00,0x00 // 'A' 0x41
    .byte 0x7C,0x66,0x7C,0x66,0x66,0x7C,0x00,0x00 // 'B' 0x42
    .byte 0x3C,0x66,0x60,0x60,0x66,0x3C,0x00,0x00 // 'C' 0x43
    .byte 0x78,0x6C,0x66,0x66,0x6C,0x78,0x00,0x00 // 'D' 0x44
    .byte 0x7E,0x60,0x78,0x60,0x60,0x7E,0x00,0x00 // 'E' 0x45
    .byte 0x7E,0x60,0x78,0x60,0x60,0x60,0x00,0x00 // 'F' 0x46
    .byte 0x3C,0x66,0x60,0x6E,0x66,0x3E,0x00,0x00 // 'G' 0x47
    .byte 0x66,0x66,0x7E,0x66,0x66,0x66,0x00,0x00 // 'H' 0x48
    .byte 0x3C,0x18,0x18,0x18,0x18,0x3C,0x00,0x00 // 'I' 0x49
    .byte 0x1E,0x0C,0x0C,0x0C,0x6C,0x38,0x00,0x00 // 'J' 0x4A
    .byte 0x66,0x6C,0x78,0x6C,0x66,0x66,0x00,0x00 // 'K' 0x4B
    .byte 0x60,0x60,0x60,0x60,0x60,0x7E,0x00,0x00 // 'L' 0x4C
    .byte 0x63,0x77,0x7F,0x6B,0x63,0x63,0x00,0x00 // 'M' 0x4D
    .byte 0x66,0x76,0x7E,0x6E,0x66,0x66,0x00,0x00 // 'N' 0x4E
    .byte 0x3C,0x66,0x66,0x66,0x66,0x3C,0x00,0x00 // 'O' 0x4F
    .byte 0x7C,0x66,0x66,0x7C,0x60,0x60,0x00,0x00 // 'P' 0x50
    .byte 0x3C,0x66,0x66,0x6A,0x6C,0x36,0x00,0x00 // 'Q' 0x51
    .byte 0x7C,0x66,0x66,0x7C,0x6C,0x66,0x00,0x00 // 'R' 0x52
    .byte 0x3C,0x60,0x3C,0x06,0x66,0x3C,0x00,0x00 // 'S' 0x53
    .byte 0x7E,0x18,0x18,0x18,0x18,0x18,0x00,0x00 // 'T' 0x54
    .byte 0x66,0x66,0x66,0x66,0x66,0x3C,0x00,0x00 // 'U' 0x55
    .byte 0x66,0x66,0x66,0x66,0x3C,0x18,0x00,0x00 // 'V' 0x56
    .byte 0x63,0x63,0x6B,0x7F,0x77,0x63,0x00,0x00 // 'W' 0x57
    .byte 0x66,0x3C,0x18,0x3C,0x66,0x66,0x00,0x00 // 'X' 0x58
    .byte 0x66,0x66,0x3C,0x18,0x18,0x18,0x00,0x00 // 'Y' 0x59
    .byte 0x7E,0x0C,0x18,0x30,0x60,0x7E,0x00,0x00 // 'Z' 0x5A
    .byte 0x3C,0x30,0x30,0x30,0x30,0x3C,0x00,0x00 // '[' 0x5B
    .byte 0x40,0x20,0x10,0x08,0x04,0x02,0x00,0x00 // '\\' 0x5C
    .byte 0x3C,0x0C,0x0C,0x0C,0x0C,0x3C,0x00,0x00 // ']' 0x5D
    .byte 0x18,0x3C,0x66,0x00,0x00,0x00,0x00,0x00 // '^' 0x5E
    .byte 0x00,0x00,0x00,0x00,0x00,0x00,0x7E,0x00 // '_' 0x5F
    .byte 0x30,0x18,0x0C,0x00,0x00,0x00,0x00,0x00 // '`' 0x60
    .byte 0x00,0x00,0x3C,0x06,0x3E,0x66,0x3E,0x00 // 'a' 0x61
    .byte 0x60,0x60,0x7C,0x66,0x66,0x66,0x7C,0x00 // 'b' 0x62
    .byte 0x00,0x00,0x3C,0x66,0x60,0x66,0x3C,0x00 // 'c' 0x63
    .byte 0x06,0x06,0x3E,0x66,0x66,0x66,0x3E,0x00 // 'd' 0x64
    .byte 0x00,0x00,0x3C,0x66,0x7E,0x60,0x3C,0x00 // 'e' 0x65
    .byte 0x1C,0x30,0x7C,0x30,0x30,0x30,0x30,0x00 // 'f' 0x66
    .byte 0x00,0x00,0x3E,0x66,0x66,0x3E,0x06,0x3C // 'g' 0x67
    .byte 0x60,0x60,0x7C,0x66,0x66,0x66,0x66,0x00 // 'h' 0x68
    .byte 0x18,0x00,0x38,0x18,0x18,0x18,0x3C,0x00 // 'i' 0x69
    .byte 0x0C,0x00,0x1C,0x0C,0x0C,0x6C,0x38,0x00 // 'j' 0x6A
    .byte 0x60,0x60,0x66,0x6C,0x78,0x6C,0x66,0x00 // 'k' 0x6B
    .byte 0x38,0x18,0x18,0x18,0x18,0x18,0x3C,0x00 // 'l' 0x6C
    .byte 0x00,0x00,0x66,0x7F,0x6B,0x63,0x63,0x00 // 'm' 0x6D
    .byte 0x00,0x00,0x7C,0x66,0x66,0x66,0x66,0x00 // 'n' 0x6E
    .byte 0x00,0x00,0x3C,0x66,0x66,0x66,0x3C,0x00 // 'o' 0x6F
    .byte 0x00,0x00,0x7C,0x66,0x66,0x7C,0x60,0x60 // 'p' 0x70
    .byte 0x00,0x00,0x3E,0x66,0x66,0x3E,0x06,0x06 // 'q' 0x71
    .byte 0x00,0x00,0x6E,0x76,0x60,0x60,0x60,0x00 // 'r' 0x72
    .byte 0x00,0x00,0x3E,0x60,0x3C,0x06,0x7C,0x00 // 's' 0x73
    .byte 0x30,0x30,0x7C,0x30,0x30,0x36,0x1C,0x00 // 't' 0x74
    .byte 0x00,0x00,0x66,0x66,0x66,0x66,0x3E,0x00 // 'u' 0x75
    .byte 0x00,0x00,0x66,0x66,0x66,0x3C,0x18,0x00 // 'v' 0x76
    .byte 0x00,0x00,0x63,0x63,0x6B,0x7F,0x36,0x00 // 'w' 0x77
    .byte 0x00,0x00,0x66,0x3C,0x18,0x3C,0x66,0x00 // 'x' 0x78
    .byte 0x00,0x00,0x66,0x66,0x3E,0x06,0x3C,0x00 // 'y' 0x79
    .byte 0x00,0x00,0x7E,0x0C,0x18,0x30,0x7E,0x00 // 'z' 0x7A
    .byte 0x1C,0x30,0x30,0x60,0x30,0x30,0x1C,0x00 // '{' 0x7B
    .byte 0x18,0x18,0x18,0x18,0x18,0x18,0x18,0x00 // '|' 0x7C
    .byte 0x38,0x0C,0x0C,0x06,0x0C,0x0C,0x38,0x00 // '}' 0x7D
    .byte 0x00,0x00,0x32,0x4C,0x00,0x00,0x00,0x00 // '~' 0x7E

// ============================================================================
// Initialized Data & BSS State Variables
// ============================================================================
.data
.align 2
g_pipe_fd:      .word -1
g_win_w:        .word 360
g_win_h:        .word 780
g_buf_w:        .word 360
g_buf_h:        .word 780
g_running:      .word 1
g_sel_idx:      .word -1

.bss
.align 3
g_heap:         .quad 0
g_window:       .quad 0
g_input:        .quad 0
g_looper:       .quad 0
g_frame:        .word 0
g_app_state:    .word 0
g_result_cnt:   .word 0
g_scroll_y:     .word 0
g_dl_pct:       .word 0
g_dl_kb:        .word 0
g_tot_kb:       .word 0
g_query_len:    .word 0
g_kb_active:    .word 0
g_touch_down:   .word 0
g_touch_y0:     .word 0
g_scroll_y0:    .word 0
g_drag_dist:    .word 0

.section .note.GNU-stack,"",%progbits
