// ============================================================================
// NanoAPK Finder v2 — 100% Procedural ARM64 (AArch64) NativeActivity Engine
// ============================================================================
// - Zero XML layouts, zero bundled PNG/SVG/TTF assets, zero classes.dex.
// - Direct RGBA_8888 framebuffer rendering + alpha-blended 32x32 app icons.
// - Built-in procedural on-screen QWERTY keyboard + hardware/IME key support.
// - Two-tab UI: [BUSCAR] (5 sources incl. Malavida) + [DESCARGAS] (APK manager).
// - Direct Linux AArch64 syscalls (mmap, munmap, read, openat, getdents64,
//   lseek, close, unlinkat) via `svc #0`.
// ============================================================================

.text
.align 2

// --- Linux AArch64 Syscalls ---
.equ SYS_UNLINKAT,  35
.equ SYS_OPENAT,    56
.equ SYS_CLOSE,     57
.equ SYS_GETDENTS64,61
.equ SYS_LSEEK,     62
.equ SYS_READ,      63
.equ SYS_MUNMAP,    215
.equ SYS_MMAP,      222
.equ AT_FDCWD,      -100
.equ PROT_RW,       3
.equ MAP_PRIV_ANON, 0x22

// --- Heap Memory Layout (1 MB mmap, all OFF_* 4KB-aligned) ---
.equ HEAP_SIZE,     0x100000    // 1 MB
.equ OFF_HTTP1,     0x00000     // 256 KB primary HTTP response buffer
.equ HTTP1_MAX,     0x3FFF0
.equ OFF_HTTP2,     0x40000     // 128 KB secondary HTTP response buffer
.equ HTTP2_MAX,     0x1FFF0
.equ OFF_RESULTS,   0x60000     // 16 * 768 = 12288 bytes
.equ RES_STRIDE,    768
.equ RES_TITLE,     0           // 64 bytes
.equ RES_VER,       64          // 24 bytes
.equ RES_SRC,       88          // 16 bytes
.equ RES_URL,       104         // 256 bytes
.equ RES_ICON_URL,  360         // 256 bytes
.equ RES_TYPE,      616         // 4 bytes (0=direct, 1=upto, 2=apkm, 3=malavida)
.equ RES_ICON_OK,   620         // 4 bytes (1 = 32x32 RGBA ready)
.equ MAX_RESULTS,   16

.equ OFF_ICONS,     0x70000     // 16 * 4096 = 64 KB (32x32 RGBA8888 per slot)
.equ ICON_STRIDE,   4096

.equ OFF_DOWNLOADS, 0x80000     // 32 * 128 = 4096 bytes
.equ DL_STRIDE,     128
.equ DL_NAME,       0           // 96 bytes
.equ DL_SIZE_KB,    96          // 8 bytes (uint64)
.equ MAX_DOWNLOADS, 32

.equ OFF_QUERY,     0x82000     // 64B  (4KB aligned)
.equ OFF_STATUS,    0x83000     // 128B (4KB aligned)
.equ OFF_URL,       0x84000     // 512B (4KB aligned)
.equ OFF_DEST,      0x85000     // 512B (4KB aligned)
.equ OFF_TEMP,      0x86000     // 256B (4KB aligned)
.equ OFF_NUM,       0x87000     // 64B  (4KB aligned)
.equ OFF_DENTS,     0x88000     // 8KB  (4KB aligned, getdents64 buffer)
.equ OFF_DATADIR,   0x8A000     // 512B (4KB aligned, cached data dir)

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

    // 1. Allocate 1 MB working heap via Linux mmap syscall
    mov x0, #0
    movz x1, #(HEAP_SIZE >> 16), lsl #16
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

    // Cache data dir into OFF_DATADIR & scan initial downloads
    bl jni_get_data_dir
    mov x20, x0
    add x0, x19, #OFF_DATADIR
    mov x1, x20
    mov w2, #460
    bl asm_strncpy
    bl refresh_downloads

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
    mov w2, w0                  // save height before clobbering x1
    mov x0, x21
    mov w1, #BUF_VIRTUAL_W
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
    movz x1, #(HEAP_SIZE >> 16), lsl #16
    mov x8, #SYS_MUNMAP
    svc #0

.Lmain_exit:
    mov x0, #0
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Input Event Processing (Touch + Keyboard)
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
    ldr x20, [sp]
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
// Touch Handler (Tabs, Search Box, Procedural QWERTY Keyboard, List, Downloads)
// ============================================================================
handle_touch_event:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    mov x19, x0
    bl AMotionEvent_getAction
    and w20, w0, #0xff

    mov x0, x19
    mov x1, #0
    bl AMotionEvent_getX
    fcvtzs w21, s0

    mov x0, x19
    mov x1, #0
    bl AMotionEvent_getY
    fcvtzs w22, s0

    // Scale X, Y -> virtual buffer coordinates (360 x buf_h)
    adrp x0, g_win_w
    ldr w1, [x0, :lo12:g_win_w]
    adrp x0, g_buf_w
    ldr w2, [x0, :lo12:g_buf_w]
    cmp w1, #1
    b.lt .Ltouch_ret
    mul w21, w21, w2
    sdiv w21, w21, w1           // w21 = vx

    adrp x0, g_win_h
    ldr w1, [x0, :lo12:g_win_h]
    adrp x0, g_buf_h
    ldr w2, [x0, :lo12:g_buf_h]
    cmp w1, #1
    b.lt .Ltouch_ret
    mul w22, w22, w2
    sdiv w22, w22, w1           // w22 = vy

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
    sub w2, w1, w22
    cmp w2, #0
    cneg w3, w2, lt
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
    b.gt .Ltouch_ret

    // 1. Tab Bar hit-test: y in [28, 49]
    cmp w22, #28
    b.lt .Ltouch_ret
    cmp w22, #49
    b.gt .Lchk_kb_first
    cmp w21, #180
    b.ge .Ltap_tab_dl
    adrp x0, g_active_tab
    str wzr, [x0, :lo12:g_active_tab]
    adrp x0, g_scroll_y
    str wzr, [x0, :lo12:g_scroll_y]
    b .Ltouch_ret

.Ltap_tab_dl:
    adrp x0, g_active_tab
    mov w1, #1
    str w1, [x0, :lo12:g_active_tab]
    adrp x0, g_kb_active
    str wzr, [x0, :lo12:g_kb_active]
    adrp x0, g_scroll_y
    str wzr, [x0, :lo12:g_scroll_y]
    bl refresh_downloads
    b .Ltouch_ret

.Lchk_kb_first:
    // 2. If procedural keyboard is active, check keyboard region: y >= buf_h - 174
    adrp x0, g_kb_active
    ldr w0, [x0, :lo12:g_kb_active]
    cbz w0, .Lchk_tab_content
    adrp x0, g_buf_h
    ldr w1, [x0, :lo12:g_buf_h]
    sub w1, w1, #174
    cmp w22, w1
    b.lt .Lchk_tab_content
    mov w0, w21
    sub w1, w22, w1             // ky = vy - (buf_h - 174)
    bl handle_vkb_tap
    b .Ltouch_ret

.Lchk_tab_content:
    adrp x0, g_active_tab
    ldr w0, [x0, :lo12:g_active_tab]
    cbnz w0, .Ltouch_downloads_tab

    // --- SEARCH TAB TAPS ---
    // Search Bar: y in [51, 81]
    cmp w22, #51
    b.lt .Ltouch_ret
    cmp w22, #81
    b.gt .Lchk_search_bottom
    cmp w21, #286
    b.ge .Ltap_go_btn
    // Tapped search input -> open procedural QWERTY keyboard
    adrp x0, g_kb_active
    mov w1, #1
    str w1, [x0, :lo12:g_kb_active]
    b .Ltouch_ret

.Ltap_go_btn:
    adrp x0, g_kb_active
    str wzr, [x0, :lo12:g_kb_active]
    mov w0, #0
    bl jni_show_keyboard
    bl start_search_async
    b .Ltouch_ret

.Lchk_search_bottom:
    // Bottom [CLR] button (when keyboard hidden): y >= buf_h - 44 && x >= 292
    adrp x0, g_buf_h
    ldr w1, [x0, :lo12:g_buf_h]
    sub w2, w1, #44
    cmp w22, w2
    b.lt .Lchk_card_tap
    cmp w21, #292
    b.lt .Ltouch_ret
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

.Lchk_card_tap:
    // Result list cards start at y = 100, height = 52 px each
    cmp w22, #100
    b.lt .Ltouch_ret
    adrp x0, g_scroll_y
    ldr w1, [x0, :lo12:g_scroll_y]
    sub w0, w22, #100
    add w0, w0, w1
    mov w1, #52
    udiv w0, w0, w1
    adrp x2, g_result_cnt
    ldr w2, [x2, :lo12:g_result_cnt]
    cmp w0, w2
    b.ge .Ltouch_ret
    bl start_download_async
    b .Ltouch_ret

    // --- DOWNLOADS TAB TAPS ---
.Ltouch_downloads_tab:
    // Top Refresh button: y in [54, 80] && x >= 256
    cmp w22, #54
    b.lt .Ltouch_ret
    cmp w22, #80
    b.gt .Lchk_dl_list_tap
    cmp w21, #256
    b.lt .Ltouch_ret
    bl refresh_downloads
    b .Ltouch_ret

.Lchk_dl_list_tap:
    // Downloaded APKs start at y = 92, height = 46 px each
    cmp w22, #92
    b.lt .Ltouch_ret
    adrp x0, g_scroll_y
    ldr w1, [x0, :lo12:g_scroll_y]
    sub w0, w22, #92
    add w0, w0, w1
    mov w1, #46
    udiv w0, w0, w1
    adrp x2, g_dl_cnt
    ldr w2, [x2, :lo12:g_dl_cnt]
    cmp w0, w2
    b.ge .Ltouch_ret

    // Check if [DEL] button (x >= 306) or install tap
    cmp w21, #306
    b.ge .Ltap_dl_delete
    bl install_downloaded_idx
    b .Ltouch_ret

.Ltap_dl_delete:
    bl delete_downloaded_idx

.Ltouch_ret:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Procedural On-Screen QWERTY Keyboard Hit-Test: handle_vkb_tap(w0=vx, w1=ky)
// Keyboard total height = 174 px (5 rows: 0..33, 34..67, 68..101, 102..135, 136..170)
// ============================================================================
handle_vkb_tap:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]

    mov w19, w0                 // vx (0..359)
    mov w20, w1                 // ky (0..173)

    // Store flash feedback timestamp
    adrp x2, g_frame
    ldr w2, [x2, :lo12:g_frame]
    adrp x3, g_vkb_flash
    str w2, [x3, :lo12:g_vkb_flash]

    cmp w20, #34
    b.lt .Lvkb_row0
    cmp w20, #68
    b.lt .Lvkb_row1
    cmp w20, #102
    b.lt .Lvkb_row2
    cmp w20, #136
    b.lt .Lvkb_row3
    b .Lvkb_row4

.Lvkb_row0:                     // "1234567890" (10 keys, x = 5 + col*35)
    sub w0, w19, #5
    cmp w0, #0
    b.lt .Lvkb_done
    mov w1, #35
    udiv w0, w0, w1
    cmp w0, #10
    b.ge .Lvkb_done
    adrp x1, vkb_row0
    add x1, x1, :lo12:vkb_row0
    ldrb w0, [x1, x0]
    b .Lvkb_append

.Lvkb_row1:                     // "qwertyuiop" (10 keys, x = 5 + col*35)
    sub w0, w19, #5
    cmp w0, #0
    b.lt .Lvkb_done
    mov w1, #35
    udiv w0, w0, w1
    cmp w0, #10
    b.ge .Lvkb_done
    adrp x1, vkb_row1
    add x1, x1, :lo12:vkb_row1
    ldrb w0, [x1, x0]
    b .Lvkb_append

.Lvkb_row2:                     // "asdfghjkl" (9 keys, x = 18 + col*36)
    sub w0, w19, #18
    cmp w0, #0
    b.lt .Lvkb_done
    mov w1, #36
    udiv w0, w0, w1
    cmp w0, #9
    b.ge .Lvkb_done
    adrp x1, vkb_row2
    add x1, x1, :lo12:vkb_row2
    ldrb w0, [x1, x0]
    b .Lvkb_append

.Lvkb_row3:                     // "zxcvbnm.-" (9 keys, x = 18 + col*36)
    sub w0, w19, #18
    cmp w0, #0
    b.lt .Lvkb_done
    mov w1, #36
    udiv w0, w0, w1
    cmp w0, #9
    b.ge .Lvkb_done
    adrp x1, vkb_row3
    add x1, x1, :lo12:vkb_row3
    ldrb w0, [x1, x0]

.Lvkb_append:
    bl query_append_char
    b .Lvkb_done

.Lvkb_row4:                     // [v] 6..46 | [IME] 50..94 | [SPACE] 98..224 | [DEL] 228..284 | [GO] 288..354
    cmp w19, #48
    b.lt .Lvkb_hide
    cmp w19, #96
    b.lt .Lvkb_ime
    cmp w19, #226
    b.lt .Lvkb_space
    cmp w19, #286
    b.lt .Lvkb_del
    // [GO]
    adrp x0, g_kb_active
    str wzr, [x0, :lo12:g_kb_active]
    mov w0, #0
    bl jni_show_keyboard
    bl start_search_async
    b .Lvkb_done

.Lvkb_hide:
    adrp x0, g_kb_active
    str wzr, [x0, :lo12:g_kb_active]
    mov w0, #0
    bl jni_show_keyboard
    b .Lvkb_done

.Lvkb_ime:
    mov w0, #1
    bl jni_show_keyboard
    b .Lvkb_done

.Lvkb_space:
    mov w0, #' '
    bl query_append_char
    b .Lvkb_done

.Lvkb_del:
    bl query_backspace

.Lvkb_done:
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

query_append_char:
    adrp x1, g_query_len
    ldr w2, [x1, :lo12:g_query_len]
    cmp w2, #31
    b.ge .Lqac_ret
    adrp x3, g_heap
    ldr x3, [x3, :lo12:g_heap]
    add x3, x3, #OFF_QUERY
    strb w0, [x3, x2]
    add w2, w2, #1
    strb wzr, [x3, x2]
    str w2, [x1, :lo12:g_query_len]
.Lqac_ret:
    ret

query_backspace:
    adrp x1, g_query_len
    ldr w2, [x1, :lo12:g_query_len]
    cbz w2, .Lqbs_ret
    sub w2, w2, #1
    str w2, [x1, :lo12:g_query_len]
    adrp x3, g_heap
    ldr x3, [x3, :lo12:g_heap]
    add x3, x3, #OFF_QUERY
    strb wzr, [x3, x2]
.Lqbs_ret:
    ret

// ============================================================================
// Hardware / IME Keyboard Handler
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

    cmp w20, #67
    b.eq .Lkey_del
    cmp w20, #66
    b.eq .Lkey_enter
    cmp w20, #160
    b.eq .Lkey_enter

    cmp w20, #29
    b.lt .Lchk_digits
    cmp w20, #54
    b.gt .Lchk_digits
    add w0, w20, #('a' - 29)
    b .Lkey_append

.Lchk_digits:
    cmp w20, #7
    b.lt .Lchk_punct
    cmp w20, #16
    b.gt .Lchk_punct
    add w0, w20, #('0' - 7)
    b .Lkey_append

.Lchk_punct:
    cmp w20, #62
    mov w1, #' '
    b.eq .Lkey_set1
    cmp w20, #56
    mov w1, #'.'
    b.eq .Lkey_set1
    cmp w20, #69
    mov w1, #'-'
    b.eq .Lkey_set1
    b .Lkey_ignore

.Lkey_set1:
    mov w0, w1

.Lkey_append:
    bl query_append_char
    b .Lkey_consumed

.Lkey_del:
    bl query_backspace
    b .Lkey_consumed

.Lkey_enter:
    adrp x0, g_kb_active
    str wzr, [x0, :lo12:g_kb_active]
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
// Clamp g_scroll_y in w1
// ============================================================================
clamp_scroll:
    adrp x2, g_active_tab
    ldr w2, [x2, :lo12:g_active_tab]
    cbnz w2, .Lcs_dl
    adrp x2, g_result_cnt
    ldr w2, [x2, :lo12:g_result_cnt]
    mov w3, #52
    mul w2, w2, w3
    adrp x3, g_buf_h
    ldr w3, [x3, :lo12:g_buf_h]
    sub w3, w3, #150
    b .Lcs_apply
.Lcs_dl:
    adrp x2, g_dl_cnt
    ldr w2, [x2, :lo12:g_dl_cnt]
    mov w3, #46
    mul w2, w2, w3
    adrp x3, g_buf_h
    ldr w3, [x3, :lo12:g_buf_h]
    sub w3, w3, #140
.Lcs_apply:
    subs w2, w2, w3
    csel w2, wzr, w2, lt
    cmp w1, #0
    csel w1, wzr, w1, lt
    cmp w1, w2
    csel w1, w2, w1, gt
    adrp x0, g_scroll_y
    str w1, [x0, :lo12:g_scroll_y]
    ret

// ============================================================================
// Downloads Directory Scanner & Manager (Direct Linux AArch64 Syscalls)
// ============================================================================
refresh_downloads:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]
    adrp x0, g_dl_cnt
    str wzr, [x0, :lo12:g_dl_cnt]

    // openat(AT_FDCWD, OFF_DATADIR, O_RDONLY, 0)
    mov w0, #AT_FDCWD
    add x1, x19, #OFF_DATADIR
    mov w2, #0
    mov w3, #0
    mov x8, #SYS_OPENAT
    svc #0
    cmp w0, #0
    b.lt .Lrd_done
    mov w20, w0                 // dir fd

    // getdents64(dir_fd, OFF_DENTS, 8192)
    mov w0, w20
    add x1, x19, #OFF_DENTS
    mov w2, #8192
    mov x8, #SYS_GETDENTS64
    svc #0
    mov x21, x0                 // bytes read

    mov w0, w20
    mov x8, #SYS_CLOSE
    svc #0

    cmp x21, #0
    b.le .Lrd_done

    add x22, x19, #OFF_DENTS    // cur dirent
    add x23, x22, x21           // end ptr
    mov w24, #0                 // dl count

.Lrd_loop:
    cmp x22, x23
    b.ge .Lrd_done
    cmp w24, #MAX_DOWNLOADS
    b.ge .Lrd_done

    ldrh w0, [x22, #16]         // d_reclen
    cbz w0, .Lrd_done
    ldrb w1, [x22, #18]         // d_type
    add x2, x22, #19            // d_name
    add x22, x22, x0            // advance to next dirent

    cmp w1, #8                  // DT_REG
    b.eq .Lrd_chk_ext
    cbnz w1, .Lrd_loop          // also allow DT_UNKNOWN (0)

.Lrd_chk_ext:
    // Check if filename ends with ".apk"
    mov x0, x2
    adrp x1, str_apk_ext
    add x1, x1, :lo12:str_apk_ext
    bl asm_strstr
    cbz x0, .Lrd_loop
    ldrb w1, [x0, #4]
    cbnz w1, .Lrd_loop          // must end right after ".apk"

    // Store slot = OFF_DOWNLOADS + w24 * DL_STRIDE
    mov w0, #DL_STRIDE
    mul w0, w24, w0
    add x3, x19, #OFF_DOWNLOADS
    add x3, x3, x0
    mov x0, x3
    mov x1, x2
    mov w2, #95
    bl asm_strncpy

    // Stat size via openat + lseek(SEEK_END) + close
    add x0, x19, #OFF_TEMP
    add x1, x19, #OFF_DATADIR
    mov w2, #180
    bl asm_strncpy
    add x0, x19, #OFF_TEMP
    adrp x1, str_slash
    add x1, x1, :lo12:str_slash
    bl asm_strcat
    mov w0, #DL_STRIDE
    mul w0, w24, w0
    add x1, x19, #OFF_DOWNLOADS
    add x1, x1, x0
    add x0, x19, #OFF_TEMP
    bl asm_strcat

    mov w0, #AT_FDCWD
    add x1, x19, #OFF_TEMP
    mov w2, #0
    mov w3, #0
    mov x8, #SYS_OPENAT
    svc #0
    mov x4, #0
    cmp w0, #0
    b.lt .Lrd_store_sz
    mov w5, w0
    mov x1, #0
    mov w2, #2                  // SEEK_END
    mov x8, #SYS_LSEEK
    svc #0
    cmp x0, #0
    csel x4, xzr, x0, lt
    lsr x4, x4, #10             // bytes -> KB
    mov w0, w5
    mov x8, #SYS_CLOSE
    svc #0

.Lrd_store_sz:
    mov w0, #DL_STRIDE
    mul w0, w24, w0
    add x3, x19, #OFF_DOWNLOADS
    add x3, x3, x0
    str x4, [x3, #DL_SIZE_KB]

    add w24, w24, #1
    adrp x0, g_dl_cnt
    str w24, [x0, :lo12:g_dl_cnt]
    b .Lrd_loop

.Lrd_done:
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #64
    ret

build_dl_fullpath:              // w0 = idx -> fills OFF_TEMP
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov w20, w0
    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]
    add x0, x19, #OFF_TEMP
    add x1, x19, #OFF_DATADIR
    mov w2, #180
    bl asm_strncpy
    add x0, x19, #OFF_TEMP
    adrp x1, str_slash
    add x1, x1, :lo12:str_slash
    bl asm_strcat
    mov w0, #DL_STRIDE
    mul w0, w20, w0
    add x1, x19, #OFF_DOWNLOADS
    add x1, x1, x0
    add x0, x19, #OFF_TEMP
    bl asm_strcat
    add x0, x19, #OFF_TEMP
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

install_downloaded_idx:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl build_dl_fullpath
    bl jni_install_apk
    ldp x29, x30, [sp], #16
    ret

delete_downloaded_idx:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl build_dl_fullpath
    mov x1, x0
    mov w0, #AT_FDCWD
    mov w2, #0
    mov x8, #SYS_UNLINKAT
    svc #0
    bl refresh_downloads
    ldp x29, x30, [sp], #16
    ret

// ============================================================================
// Background Search & Download Launchers
// ============================================================================
start_search_async:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    adrp x0, g_app_state
    ldr w1, [x0, :lo12:g_app_state]
    cbnz w1, .Lssa_ret
    adrp x1, g_query_len
    ldr w1, [x1, :lo12:g_query_len]
    cbz w1, .Lssa_ret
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
    mov w2, w0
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
// Background Worker: Search 5 Sources + Stream 32x32 App Icons
// ============================================================================
search_worker:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    adrp x0, g_result_cnt
    str wzr, [x0, :lo12:g_result_cnt]
    adrp x0, g_scroll_y
    str wzr, [x0, :lo12:g_scroll_y]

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

    // 2. Malavida HTML
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_malavida
    add x1, x1, :lo12:str_srch_malavida
    mov w2, #120
    bl asm_strncpy
    bl query_malavida

    // 3. F-Droid HTML + v1 JSON API
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_fdroid
    add x1, x1, :lo12:str_srch_fdroid
    mov w2, #120
    bl asm_strncpy
    bl query_fdroid

    // 4. Uptodown HTML
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_uptodown
    add x1, x1, :lo12:str_srch_uptodown
    mov w2, #120
    bl asm_strncpy
    bl query_uptodown

    // 5. APKMirror HTML
    add x0, x19, #OFF_STATUS
    adrp x1, str_srch_apkmirror
    add x1, x1, :lo12:str_srch_apkmirror
    mov w2, #120
    bl asm_strncpy
    bl query_apkmirror

    adrp x0, g_result_cnt
    ldr w20, [x0, :lo12:g_result_cnt]
    cbz w20, .Lsw_none

    // Status: "FOUND N APKS (LOADING ICONS...)"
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

    // Fetch 32x32 RGBA icons asynchronously into OFF_ICONS
    b .Lsw_done
    mov w21, #0
.Lsw_icon_loop:
    cmp w21, w20
    b.ge .Lsw_done
    mov w0, #RES_STRIDE
    mul w0, w21, w0
    add x22, x19, #OFF_RESULTS
    add x22, x22, x0
    add x0, x22, #RES_ICON_URL
    ldrb w1, [x0]
    cbz w1, .Lsw_icon_next

    mov w1, #ICON_STRIDE
    mul w2, w21, w1
    add x1, x19, #OFF_ICONS
    add x1, x1, x2
    bl jni_fetch_icon
    cbnz w0, .Lsw_icon_next
    dmb ish
    mov w0, #1
    str w0, [x22, #RES_ICON_OK]
.Lsw_icon_next:
    add w21, w21, #1
    b .Lsw_icon_loop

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
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 1: Aptoide JSON API (extracts title, version, APK path, AND icon URL)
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

    add x20, x19, #OFF_HTTP1
    mov w21, #0

.Lap_loop:
    cmp w21, #4
    b.ge .Lap_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lap_done

    mov x0, x20
    adrp x1, pat_data_obj
    add x1, x1, :lo12:pat_data_obj
    bl asm_strstr
    cbz x0, .Lap_done
    add x20, x0, #8

    bl alloc_result_slot
    cbz x0, .Lap_done
    mov x22, x0

    // "name":"..."
    mov x0, x20
    adrp x1, pat_json_name
    add x1, x1, :lo12:pat_json_name
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #8
    add x1, x22, #RES_TITLE
    mov w2, #63
    bl copy_json_str

    // "icon":"https://..." (optional)
    mov x0, x20
    adrp x1, pat_json_icon
    add x1, x1, :lo12:pat_json_icon
    bl asm_strstr
    cbz x0, .Lap_ver
    sub x1, x0, x20
    cmp x1, #1800
    b.gt .Lap_ver
    add x0, x0, #8
    add x1, x22, #RES_ICON_URL
    mov w2, #255
    bl copy_json_str

.Lap_ver:
    // "vername":"..."
    mov x0, x20
    adrp x1, pat_json_ver
    add x1, x1, :lo12:pat_json_ver
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #11
    add x1, x22, #RES_VER
    mov w2, #23
    bl copy_json_str

    // "path":"https://...apk"
    mov x0, x20
    adrp x1, pat_json_path
    add x1, x1, :lo12:pat_json_path
    bl asm_strstr
    cbz x0, .Lap_loop
    add x0, x0, #8
    add x1, x22, #RES_URL
    mov w2, #255
    bl copy_json_str
    mov x20, x0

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
    str wzr, [x22, #RES_TYPE]

    bl commit_result_slot
    add w21, w21, #1
    b .Lap_loop

.Lap_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 2: Malavida (https://www.malavida.com/en/s/<query>)
// ============================================================================
query_malavida:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

    adrp x19, g_heap
    ldr x19, [x19, :lo12:g_heap]

    add x0, x19, #OFF_URL
    adrp x1, str_url_malavida
    add x1, x1, :lo12:str_url_malavida
    mov w2, #256
    bl asm_strncpy
    // Malavida search path uses '-' for spaces in OFF_QUERY
    add x0, x19, #OFF_QUERY
    add x1, x19, #OFF_NUM
    bl slug_encode
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_NUM
    bl asm_strcat

    add x0, x19, #OFF_URL
    add x1, x19, #OFF_HTTP1
    mov w2, #HTTP1_MAX
    bl jni_http_get
    cmp w0, #16
    b.lt .Lmv_done

    add x20, x19, #OFF_HTTP1
    mov w21, #0

.Lmv_loop:
    cmp w21, #3
    b.ge .Lmv_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lmv_done

    // Find app card link: "https://www.malavida.com/en/soft/"
    mov x0, x20
    adrp x1, pat_mv_soft
    add x1, x1, :lo12:pat_mv_soft
    bl asm_strstr
    cbz x0, .Lmv_done
    mov x2, x0

    bl alloc_result_slot
    cbz x0, .Lmv_done
    mov x22, x0

    mov x0, x2
    add x1, x22, #RES_URL
    mov w2, #235
    bl copy_until_quote
    mov x20, x0

    // Ensure it ends with /download (if not already)
    add x0, x22, #RES_URL
    adrp x1, pat_android_seg
    add x1, x1, :lo12:pat_android_seg
    bl asm_strstr
    cbz x0, .Lmv_loop

    add x0, x22, #RES_URL
    adrp x1, str_dl_suffix_mv
    add x1, x1, :lo12:str_dl_suffix_mv
    bl asm_strcat

    // Try finding nearby Malavida icon: "https://imag.malavida.com/mvimg/"
    sub x0, x2, #400
    add x1, x19, #OFF_HTTP1
    cmp x0, x1
    csel x0, x1, x0, lt
    adrp x1, pat_mv_icon
    add x1, x1, :lo12:pat_mv_icon
    bl asm_strstr
    cbz x0, .Lmv_title
    sub x1, x0, x2
    cmp x1, #800
    b.gt .Lmv_title
    add x1, x22, #RES_ICON_URL
    mov w2, #255
    bl copy_until_quote

.Lmv_title:
    // Title after '>' or from slug
    mov x0, x20
    adrp x1, pat_gt
    add x1, x1, :lo12:pat_gt
    bl asm_strstr
    cbz x0, .Lmv_loop
    add x0, x0, #1
    add x1, x22, #RES_TITLE
    mov w2, #63
    bl copy_html_text
    add x0, x22, #RES_TITLE
    ldrb w0, [x0]
    cbnz w0, .Lmv_meta
    // Fallback title from URL slug after /soft/
    add x0, x2, #33
    add x1, x22, #RES_TITLE
    mov w2, #40
    bl copy_token_until_slash_quote

.Lmv_meta:
    add x0, x22, #RES_VER
    adrp x1, str_latest
    add x1, x1, :lo12:str_latest
    mov w2, #23
    bl asm_strncpy
    add x0, x22, #RES_SRC
    adrp x1, src_malavida
    add x1, x1, :lo12:src_malavida
    mov w2, #15
    bl asm_strncpy
    mov w0, #3                  // 3 = resolve Malavida /download page
    str w0, [x22, #RES_TYPE]

    bl commit_result_slot
    add w21, w21, #1
    b .Lmv_loop

.Lmv_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 3: F-Droid (HTML -> /api/v1/packages/<pkg> + repo icon)
// ============================================================================
query_fdroid:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]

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

    add x20, x19, #OFF_HTTP1
    mov w21, #0

.Lfd_loop:
    cmp w21, #3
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
    add x0, x0, #10
    sub sp, sp, #64
    mov x1, sp
    mov w2, #60
    bl copy_token_until_slash_quote
    mov x20, x0
    ldrb w0, [sp]
    cbz w0, .Lfd_skip_pop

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

    add x0, x22, #RES_TITLE
    mov x1, sp
    mov w2, #63
    bl asm_strncpy

    add x0, x19, #OFF_HTTP2
    adrp x1, pat_fd_vername
    add x1, x1, :lo12:pat_fd_vername
    bl asm_strstr
    cbz x0, .Lfd_skip_pop
    add x0, x0, #15
    add x1, x22, #RES_VER
    mov w2, #23
    bl copy_json_str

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

    // Build APK URL: https://f-droid.org/repo/<pkg>_<vercode>.apk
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

    // Build Icon URL: https://f-droid.org/repo/<pkg>/en-US/icon.png
    add x0, x22, #RES_ICON_URL
    adrp x1, str_url_fdroid_repo
    add x1, x1, :lo12:str_url_fdroid_repo
    mov w2, #255
    bl asm_strncpy
    add x0, x22, #RES_ICON_URL
    mov x1, sp
    bl asm_strcat
    add x0, x22, #RES_ICON_URL
    adrp x1, str_fdroid_icon_end
    add x1, x1, :lo12:str_fdroid_icon_end
    bl asm_strcat

    add x0, x22, #RES_SRC
    adrp x1, src_fdroid
    add x1, x1, :lo12:src_fdroid
    mov w2, #15
    bl asm_strncpy
    str wzr, [x22, #RES_TYPE]

    bl commit_result_slot
    add w21, w21, #1

.Lfd_skip_pop:
    add sp, sp, #64
    b .Lfd_loop

.Lfd_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
// Source 4: Uptodown HTML (also extracts img.utdstc.com icon)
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
    cmp w21, #3
    b.ge .Lup_done
    adrp x0, g_result_cnt
    ldr w0, [x0, :lo12:g_result_cnt]
    cmp w0, #MAX_RESULTS
    b.ge .Lup_done

    mov x0, x20
    adrp x1, pat_uptodown_href
    add x1, x1, :lo12:pat_uptodown_href
    bl asm_strstr
    cbz x0, .Lup_done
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
    add x2, x2, #1
    bl alloc_result_slot
    cbz x0, .Lup_done
    mov x22, x0

    mov x0, x2
    add x1, x22, #RES_URL
    mov w2, #240
    bl copy_until_quote
    mov x20, x0

    add x0, x22, #RES_URL
    adrp x1, str_dl_suffix
    add x1, x1, :lo12:str_dl_suffix
    bl asm_strcat

    // Look backward for Uptodown icon: "https://img.utdstc.com/icon/"
    sub x0, x2, #500
    add x1, x19, #OFF_HTTP1
    cmp x0, x1
    csel x0, x1, x0, lt
    adrp x1, pat_upto_icon
    add x1, x1, :lo12:pat_upto_icon
    bl asm_strstr
    cbz x0, .Lup_title
    sub x1, x0, x2
    cmp x1, #700
    b.gt .Lup_title
    add x1, x22, #RES_ICON_URL
    mov w2, #255
    bl copy_until_quote

.Lup_title:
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
    mov w0, #1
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
// Source 5: APKMirror HTML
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
    add x20, x0, #18

    mov x0, x20
    adrp x1, pat_href
    add x1, x1, :lo12:pat_href
    bl asm_strstr
    cbz x0, .Lam_done
    add x2, x0, #6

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
    mov w0, #2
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
// Background Worker: Resolve, Download to Named APK File, Launch Installer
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
    add x21, x21, x0

    // Build destination file path: <datadir>/<sanitized_title>.apk
    add x0, x19, #OFF_DEST
    add x1, x19, #OFF_DATADIR
    mov w2, #360
    bl asm_strncpy
    add x0, x19, #OFF_DEST
    adrp x1, str_slash
    add x1, x1, :lo12:str_slash
    bl asm_strcat
    add x0, x21, #RES_TITLE
    add x1, x19, #OFF_TEMP
    bl make_safe_filename
    add x0, x19, #OFF_DEST
    add x1, x19, #OFF_TEMP
    bl asm_strcat
    add x0, x19, #OFF_DEST
    adrp x1, str_apk_ext
    add x1, x1, :lo12:str_apk_ext
    bl asm_strcat

    // Copy source URL to OFF_URL
    add x0, x19, #OFF_URL
    add x1, x21, #RES_URL
    mov w2, #510
    bl asm_strncpy

    ldr w22, [x21, #RES_TYPE]
    cbz w22, .Ldl_start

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

    cmp w22, #1
    b.eq .Lres_upto
    cmp w22, #3
    b.eq .Lres_malavida
    b .Lres_apkm

.Lres_upto:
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
    mov x0, x2
    add x1, x19, #OFF_TEMP
    mov w2, #250
    bl copy_until_quote
    add x0, x19, #OFF_URL
    add x1, x19, #OFF_TEMP
    bl asm_strcat
    b .Ldl_start

.Lres_malavida:
    // Malavida download page contains direct dl.malavida.com or .apk URL
    add x0, x19, #OFF_HTTP2
    adrp x1, pat_mv_dl
    add x1, x1, :lo12:pat_mv_dl
    bl asm_strstr
    cbnz x0, .Lres_copy_url
    add x0, x19, #OFF_HTTP2
    adrp x1, pat_mv_btn
    add x1, x1, :lo12:pat_mv_btn
    bl asm_strstr
    cbz x0, .Ldl_fail
    adrp x1, pat_href
    add x1, x1, :lo12:pat_href
    bl asm_strstr
    cbz x0, .Ldl_fail
    add x0, x0, #6
    add x1, x19, #OFF_URL
    mov w2, #510
    bl copy_until_quote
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

    bl refresh_downloads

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
// Procedural Framebuffer Renderer (Header + Tabs + Search/Downloads + Keyboard)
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
    cmp w0, #4                  // Avoid overflow if RGB_565
    b.eq .Lrf_unlock

    adrp x0, g_buf_w
    str w20, [x0, :lo12:g_buf_w]
    adrp x0, g_buf_h
    str w21, [x0, :lo12:g_buf_h]

    adrp x0, g_frame
    ldr w24, [x0, :lo12:g_frame]
    add w1, w24, #1
    str w1, [x0, :lo12:g_frame]

    adrp x0, g_heap
    ldr x25, [x0, :lo12:g_heap]

    // ------------------------------------------------------------------------
    // 1. Procedural Demoscene Bitwise Plasma Background
    // ------------------------------------------------------------------------
    mov w10, #0
.Lbg_y:
    cmp w10, w21
    b.ge .Lbg_done
    mul w11, w10, w22
    add x12, x23, x11, lsl #2
    and w13, w10, #1
    mov w14, #0
.Lbg_x:
    cmp w14, w20
    b.ge .Lbg_next_y
    add w0, w14, w24
    sub w1, w10, w24, lsr #1
    eor w2, w0, w1
    and w3, w2, #0x1F
    add w4, w3, #8
    lsr w5, w3, #1
    add w5, w5, #4
    lsr w6, w3, #2
    add w6, w6, #2
    cbz w13, .Lbg_noscan
    sub w4, w4, #4
    sub w5, w5, #2
.Lbg_noscan:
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
    // 2. Procedural Header (y = 0..27) + Tab Bar (y = 28..48)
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

    mov w0, #10
    mov w1, #10
    adrp x2, str_title
    add x2, x2, :lo12:str_title
    mov w3, #-1
    mov w4, #24
    bl rf_draw_text

    sub w0, w20, #50
    mov w1, #10
    adrp x2, str_arch
    add x2, x2, :lo12:str_arch
    movz w3, #0xFF80, lsl #16
    movk w3, #0xFF80
    mov w4, #8
    bl rf_draw_text

    // Tab 0 [BUSCAR] (x=0..180, y=28..48) & Tab 1 [DESCARGAS] (x=180..360)
    adrp x0, g_active_tab
    ldr w26, [x0, :lo12:g_active_tab]

    // Tab 0 background
    mov w0, #0
    mov w1, #28
    mov w2, #180
    mov w3, #20
    movz w4, #0xFF40, lsl #16
    movk w4, #0x2818
    movz w5, #0xFF20, lsl #16
    movk w5, #0x120A
    cmp w26, #0
    csel w4, w4, w5, eq
    bl rf_fill_rect

    // Tab 1 background
    mov w0, #180
    mov w1, #28
    mov w2, #180
    mov w3, #20
    movz w4, #0xFF40, lsl #16
    movk w4, #0x2818
    movz w5, #0xFF20, lsl #16
    movk w5, #0x120A
    cmp w26, #1
    csel w4, w4, w5, eq
    bl rf_fill_rect

    // Active tab bottom neon underline
    mov w0, #0
    mov w1, #180
    cmp w26, #0
    csel w0, w0, w1, eq
    mov w1, #46
    mov w2, #180
    mov w3, #2
    movz w4, #0xFFF0, lsl #16
    movk w4, #0xEA00
    bl rf_fill_rect

    // Tab labels
    mov w0, #62
    mov w1, #34
    adrp x2, str_tab_search
    add x2, x2, :lo12:str_tab_search
    mov w3, #-1
    mov w4, #10
    bl rf_draw_text

    mov w0, #226
    mov w1, #34
    adrp x2, str_tab_downloads
    add x2, x2, :lo12:str_tab_downloads
    mov w3, #-1
    mov w4, #12
    bl rf_draw_text

    cbnz w26, .Lrender_downloads_tab

    // ========================================================================
    // TAB 0: SEARCH UI
    // ========================================================================
    mov w0, #8
    mov w1, #53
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
    mov w1, #55
    mov w2, #270
    mov w3, #22
    movz w4, #0xFF20, lsl #16
    movk w4, #0x1008
    bl rf_fill_rect

    adrp x0, g_query_len
    ldr w0, [x0, :lo12:g_query_len]
    cbz w0, .Lsb_placeholder
    mov w0, #14
    mov w1, #62
    add x2, x25, #OFF_QUERY
    mov w3, #-1
    mov w4, #32
    bl rf_draw_text
    b .Lsb_cursor

.Lsb_placeholder:
    mov w0, #14
    mov w1, #62
    adrp x2, str_hint
    add x2, x2, :lo12:str_hint
    movz w3, #0xFF90, lsl #16
    movk w3, #0x7060
    mov w4, #32
    bl rf_draw_text

.Lsb_cursor:
    tst w24, #16
    b.eq .Lgo_btn
    adrp x0, g_query_len
    ldr w0, [x0, :lo12:g_query_len]
    lsl w0, w0, #3
    add w0, w0, #14
    cmp w0, #270
    b.ge .Lgo_btn
    mov w1, #70
    mov w2, #7
    mov w3, #2
    movz w4, #0xFFFF, lsl #16
    movk w4, #0xE000
    bl rf_fill_rect

.Lgo_btn:
    mov w0, #288
    mov w1, #53
    mov w2, #64
    mov w3, #26
    movz w4, #0xFF40, lsl #16
    movk w4, #0xC000
    adrp x5, g_app_state
    ldr w5, [x5, :lo12:g_app_state]
    cbz w5, .Lgo_col
    movz w4, #0xFF40, lsl #16
    movk w4, #0x90D0
.Lgo_col:
    bl rf_fill_rect

    mov w0, #304
    mov w1, #62
    adrp x2, str_go
    add x2, x2, :lo12:str_go
    movz w3, #0xFF10, lsl #16
    movk w3, #0x1008
    mov w4, #6
    bl rf_draw_text

    // Status Strip (y = 85)
    mov w0, #10
    mov w1, #85
    add x2, x25, #OFF_STATUS
    movz w3, #0xFFE0, lsl #16
    movk w3, #0xF080
    mov w4, #42
    bl rf_draw_text

    // Results List (y = 100 .. bottom_clip)
    adrp x0, g_result_cnt
    ldr w26, [x0, :lo12:g_result_cnt]
    adrp x0, g_scroll_y
    ldr w27, [x0, :lo12:g_scroll_y]
    sub w28, w21, #48
    adrp x0, g_kb_active
    ldr w0, [x0, :lo12:g_kb_active]
    cbz w0, .Llist_loop_init
    sub w28, w21, #176

.Llist_loop_init:
    mov w10, #0
.Lcard_loop:
    cmp w10, w26
    b.ge .Lcards_done

    mov w0, #52
    mul w11, w10, w0
    add w11, w11, #100
    sub w11, w11, w27           // card_y

    add w12, w11, #48
    cmp w12, #100
    b.lt .Lcard_next
    cmp w11, w28
    b.ge .Lcards_done

    stp x10, x11, [sp, #-16]!

    // Card box (48px tall)
    mov w0, #8
    mov w1, w11
    mov w2, #344
    mov w3, #48
    movz w4, #0xFF34, lsl #16
    movk w4, #0x2014
    bl rf_fill_rect

    // Left neon stripe
    mov w0, #8
    mov w1, w11
    mov w2, #4
    mov w3, #48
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

    // App Icon (32x32 at x=16, y=card_y+8)
    ldr w0, [x12, #RES_ICON_OK]
    cbz w0, .Ldraw_proc_icon
    ldr x10, [sp, #16]          // restore slot index
    mov w0, #ICON_STRIDE
    mul w0, w10, w0
    add x2, x25, #OFF_ICONS
    add x2, x2, x0              // x2 = 32x32 RGBA pixel array
    mov w0, #16
    add w1, w11, #8
    bl rf_draw_bitmap_32x32
    b .Ldraw_card_text

.Ldraw_proc_icon:
    // Procedural fallback icon box + initial letter
    mov w0, #16
    add w1, w11, #8
    mov w2, #32
    mov w3, #32
    movz w4, #0xFF55, lsl #16
    movk w4, #0x3520
    bl rf_fill_rect
    ldr x12, [sp]
    ldr x11, [sp, #24]
    mov w0, #28
    add w1, w11, #20
    add x2, x12, #RES_TITLE
    mov w3, #-1
    mov w4, #1
    bl rf_draw_text

.Ldraw_card_text:
    ldr x12, [sp]
    ldr x11, [sp, #24]
    mov w0, #54
    add w1, w11, #10
    add x2, x12, #RES_TITLE
    mov w3, #-1
    mov w4, #32
    bl rf_draw_text

    ldr x12, [sp]
    ldr x11, [sp, #24]
    mov w0, #54
    add w1, w11, #28
    add x2, x12, #RES_SRC
    movz w3, #0xFFA0, lsl #16
    movk w3, #0xE860
    mov w4, #11
    bl rf_draw_text

    ldr x12, [sp], #16
    ldr x11, [sp, #8]
    mov w0, #150
    add w1, w11, #28
    add x2, x12, #RES_VER
    movz w3, #0xFFC0, lsl #16
    movk w3, #0xB0A0
    mov w4, #18
    bl rf_draw_text

    ldr x11, [sp, #8]
    mov w0, #326
    add w1, w11, #14
    movz w2, #0xFF80, lsl #16
    movk w2, #0xFF40
    bl rf_draw_dl_icon

    ldp x10, x11, [sp], #16
.Lcard_next:
    add w10, w10, #1
    b .Lcard_loop
.Lcards_done:

    // If keyboard active, render procedural QWERTY keyboard over bottom 174px
    adrp x0, g_kb_active
    ldr w0, [x0, :lo12:g_kb_active]
    cbz w0, .Lrender_bottom_bar
    bl render_vkb
    b .Lrf_unlock

    // ========================================================================
    // TAB 1: DOWNLOADS MANAGER UI
    // ========================================================================
.Lrender_downloads_tab:
    // Title + [REFRESH] button
    mov w0, #10
    mov w1, #62
    adrp x2, str_dl_hdr
    add x2, x2, :lo12:str_dl_hdr
    movz w3, #0xFFE0, lsl #16
    movk w3, #0xF080
    mov w4, #28
    bl rf_draw_text

    mov w0, #256
    mov w1, #54
    mov w2, #96
    mov w3, #26
    movz w4, #0xFF60, lsl #16
    movk w4, #0x8020
    bl rf_fill_rect
    mov w0, #268
    mov w1, #63
    adrp x2, str_refresh
    add x2, x2, :lo12:str_refresh
    mov w3, #-1
    mov w4, #9
    bl rf_draw_text

    adrp x0, g_dl_cnt
    ldr w26, [x0, :lo12:g_dl_cnt]
    cbnz w26, .Ldl_list_start
    mov w0, #40
    mov w1, #140
    adrp x2, str_dl_empty
    add x2, x2, :lo12:str_dl_empty
    movz w3, #0xFFB0, lsl #16
    movk w3, #0x9080
    mov w4, #36
    bl rf_draw_text
    b .Lrender_bottom_bar

.Ldl_list_start:
    adrp x0, g_scroll_y
    ldr w27, [x0, :lo12:g_scroll_y]
    sub w28, w21, #48
    mov w10, #0

.Ldl_card_loop:
    cmp w10, w26
    b.ge .Lrender_bottom_bar
    mov w0, #46
    mul w11, w10, w0
    add w11, w11, #92
    sub w11, w11, w27
    add w12, w11, #42
    cmp w12, #92
    b.lt .Ldl_card_next
    cmp w11, w28
    b.ge .Lrender_bottom_bar

    stp x10, x11, [sp, #-16]!

    mov w0, #8
    mov w1, w11
    mov w2, #344
    mov w3, #42
    movz w4, #0xFF34, lsl #16
    movk w4, #0x2014
    bl rf_fill_rect

    // Green APK badge
    mov w0, #8
    mov w1, w11
    mov w2, #4
    mov w3, #42
    movz w4, #0xFF40, lsl #16
    movk w4, #0xD000
    bl rf_fill_rect

    mov w0, #DL_STRIDE
    mul w0, w10, w0
    add x12, x25, #OFF_DOWNLOADS
    add x12, x12, x0
    stp x12, xzr, [sp, #-16]!

    mov w0, #18
    add w1, w11, #8
    mov x2, x12
    mov w3, #-1
    mov w4, #34
    bl rf_draw_text

    ldr x12, [sp], #16
    ldr w0, [x12, #DL_SIZE_KB]
    add x1, x25, #OFF_NUM
    bl int_to_str
    add x0, x25, #OFF_NUM
    adrp x1, str_kb_tap
    add x1, x1, :lo12:str_kb_tap
    bl asm_strcat
    ldr x11, [sp, #8]
    mov w0, #18
    add w1, w11, #26
    add x2, x25, #OFF_NUM
    movz w3, #0xFFA0, lsl #16
    movk w3, #0xE860
    mov w4, #28
    bl rf_draw_text

    // [X] delete button (x=310..346, y=card_y+8..card_y+34)
    ldr x11, [sp, #8]
    mov w0, #310
    add w1, w11, #8
    mov w2, #36
    mov w3, #26
    movz w4, #0xFF30, lsl #16
    movk w4, #0x2090
    bl rf_fill_rect
    ldr x11, [sp, #8]
    mov w0, #324
    add w1, w11, #17
    adrp x2, str_x
    add x2, x2, :lo12:str_x
    mov w3, #-1
    mov w4, #2
    bl rf_draw_text

    ldp x10, x11, [sp], #16
.Ldl_card_next:
    add w10, w10, #1
    b .Ldl_card_loop

    // ========================================================================
    // Bottom Bar (Progress Bar when downloading, or Legend + [CLR])
    // ========================================================================
.Lrender_bottom_bar:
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

    mov w0, #10
    sub w1, w21, #26
    adrp x2, str_sources
    add x2, x2, :lo12:str_sources
    movz w3, #0xFFB0, lsl #16
    movk w3, #0x8070
    mov w4, #35
    bl rf_draw_text

    mov w0, #296
    sub w1, w21, #34
    mov w2, #56
    mov w3, #24
    movz w4, #0xFF50, lsl #16
    movk w4, #0x3080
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
    mov w0, #10
    sub w1, w21, #34
    mov w2, #340
    mov w3, #20
    movz w4, #0xFF38, lsl #16
    movk w4, #0x2418
    bl rf_fill_rect

    adrp x0, g_dl_pct
    ldr w26, [x0, :lo12:g_dl_pct]
    mov w0, #336
    mul w27, w26, w0
    mov w0, #100
    udiv w27, w27, w0

    sub w11, w21, #32
    add w12, w11, #16
.Lpb_y:
    cmp w11, w12
    b.ge .Lpb_txt
    mul w0, w11, w22
    add x1, x23, x0, lsl #2
    add x1, x1, #48
    mov w14, #0
.Lpb_x:
    cmp w14, w27
    b.ge .Lpb_ny
    add w3, w14, w11
    add w3, w3, w24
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
// Procedural On-Screen QWERTY Keyboard Renderer (174 px at bottom)
// ============================================================================
render_vkb:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]

    sub w19, w21, #174          // y0 = buf_h - 174
    // Background panel + top neon divider
    mov w0, #0
    mov w1, w19
    mov w2, w20
    mov w3, #174
    movz w4, #0xFF1C, lsl #16
    movk w4, #0x100A
    bl rf_fill_rect

    mov w0, #0
    mov w1, w19
    mov w2, w20
    mov w3, #2
    movz w4, #0xFFF0, lsl #16
    movk w4, #0xEA00
    bl rf_fill_rect

    // Row 0: 10 keys ("1234567890")
    add w0, w19, #4
    mov w1, #5
    mov w2, #35
    mov w3, #10
    adrp x4, vkb_row0
    add x4, x4, :lo12:vkb_row0
    bl rf_draw_key_row

    // Row 1: 10 keys ("qwertyuiop")
    add w0, w19, #38
    mov w1, #5
    mov w2, #35
    mov w3, #10
    adrp x4, vkb_row1
    add x4, x4, :lo12:vkb_row1
    bl rf_draw_key_row

    // Row 2: 9 keys ("asdfghjkl")
    add w0, w19, #72
    mov w1, #18
    mov w2, #36
    mov w3, #9
    adrp x4, vkb_row2
    add x4, x4, :lo12:vkb_row2
    bl rf_draw_key_row

    // Row 3: 9 keys ("zxcvbnm.-")
    add w0, w19, #106
    mov w1, #18
    mov w2, #36
    mov w3, #9
    adrp x4, vkb_row3
    add x4, x4, :lo12:vkb_row3
    bl rf_draw_key_row

    // Row 4 action buttons (y = y0 + 140, h = 30)
    add w24, w19, #140
    // [v] hide (x=6, w=40)
    mov w0, #6
    mov w1, w24
    mov w2, #40
    mov w3, #30
    movz w4, #0xFF40, lsl #16
    movk w4, #0x2820
    bl rf_fill_rect
    mov w0, #22
    add w1, w24, #11
    adrp x2, str_v
    add x2, x2, :lo12:str_v
    mov w3, #-1
    mov w4, #2
    bl rf_draw_text

    // [IME] native keyboard trigger (x=50, w=44)
    mov w0, #50
    mov w1, w24
    mov w2, #44
    mov w3, #30
    movz w4, #0xFF55, lsl #16
    movk w4, #0x3020
    bl rf_fill_rect
    mov w0, #60
    add w1, w24, #11
    adrp x2, str_ime
    add x2, x2, :lo12:str_ime
    mov w3, #-1
    mov w4, #4
    bl rf_draw_text

    // [SPACE] (x=98, w=126)
    mov w0, #98
    mov w1, w24
    mov w2, #126
    mov w3, #30
    movz w4, #0xFF44, lsl #16
    movk w4, #0x2A1C
    bl rf_fill_rect
    mov w0, #141
    add w1, w24, #11
    adrp x2, str_space
    add x2, x2, :lo12:str_space
    mov w3, #-1
    mov w4, #6
    bl rf_draw_text

    // [DEL] (x=228, w=56)
    mov w0, #228
    mov w1, w24
    mov w2, #56
    mov w3, #30
    movz w4, #0xFF40, lsl #16
    movk w4, #0x2880
    bl rf_fill_rect
    mov w0, #244
    add w1, w24, #11
    adrp x2, str_del
    add x2, x2, :lo12:str_del
    mov w3, #-1
    mov w4, #4
    bl rf_draw_text

    // [GO] (x=288, w=66)
    mov w0, #288
    mov w1, w24
    mov w2, #66
    mov w3, #30
    movz w4, #0xFF40, lsl #16
    movk w4, #0xC000
    bl rf_fill_rect
    mov w0, #313
    add w1, w24, #11
    adrp x2, str_go
    add x2, x2, :lo12:str_go
    movz w3, #0xFF10, lsl #16
    movk w3, #0x1008
    mov w4, #3
    bl rf_draw_text

    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #64
    ret

// rf_draw_key_row(w0=y, w1=x0, w2=pitch, w3=count, x4=chars)
rf_draw_key_row:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x24, [sp, #16]
    stp x25, x26, [sp, #32]
    stp x27, xzr, [sp, #48]

    mov w19, w0                 // y
    mov w24, w1                 // x
    mov w25, w2                 // pitch
    mov w26, w3                 // count
    mov x27, x4                 // chars ptr

.Ldkr_loop:
    cbz w26, .Ldkr_done
    // Keycap background
    mov w0, w24
    mov w1, w19
    sub w2, w25, #2
    mov w3, #30
    movz w4, #0xFF42, lsl #16
    movk w4, #0x281A
    bl rf_fill_rect

    // Top highlight 1px bevel
    mov w0, w24
    mov w1, w19
    sub w2, w25, #2
    mov w3, #1
    movz w4, #0xFF80, lsl #16
    movk w4, #0x5038
    bl rf_fill_rect

    // Centered 8x8 glyph
    sub w0, w25, #10
    lsr w0, w0, #1
    add w0, w24, w0
    add w1, w19, #11
    ldrb w2, [x27], #1
    mov w3, #-1
    bl rf_draw_char

    add w24, w24, w25
    sub w26, w26, #1
    b .Ldkr_loop

.Ldkr_done:
    ldp x27, xzr, [sp, #48]
    ldp x25, x26, [sp, #32]
    ldp x19, x24, [sp, #16]
    ldp x29, x30, [sp], #64
    ret

// ============================================================================
// Procedural Drawing Primitives (read x20=w, x21=h, x22=stride, x23=bits)
// ============================================================================

// rf_draw_bitmap_32x32(w0=x, w1=y, x2=pixels_rgba) with alpha blending
rf_draw_bitmap_32x32:
    mov w3, #0                  // row = 0..31
.Lbm_y:
    cmp w3, #32
    b.ge .Lbm_ret
    add w4, w1, w3              // py
    cmp w4, #0
    b.lt .Lbm_ny
    cmp w4, w21
    b.ge .Lbm_ret
    mul w5, w4, w22
    add x6, x23, x5, lsl #2     // dst row
    mov w7, #0                  // col = 0..31
.Lbm_x:
    cmp w7, #32
    b.ge .Lbm_ny
    ldr w9, [x2], #4
    add w8, w0, w7              // px
    cmp w8, #0
    b.lt .Lbm_nx
    cmp w8, w20
    b.ge .Lbm_nx
    lsr w10, w9, #24            // alpha 0..255
    cbz w10, .Lbm_nx
    cmp w10, #250
    b.lt .Lbm_blend
    str w9, [x6, x8, lsl #2]
    b .Lbm_nx
.Lbm_blend:
    ldr w11, [x6, x8, lsl #2]   // dst pixel
    mov w12, #255
    sub w12, w12, w10           // inv_alpha
    // R
    and w13, w9, #0xFF
    and w14, w11, #0xFF
    mul w13, w13, w10
    madd w13, w14, w12, w13
    lsr w13, w13, #8
    // G
    ubfx w14, w9, #8, #8
    ubfx w15, w11, #8, #8
    mul w14, w14, w10
    madd w14, w15, w12, w14
    lsr w14, w14, #8
    // B
    ubfx w15, w9, #16, #8
    ubfx w16, w11, #16, #8
    mul w15, w15, w10
    madd w15, w16, w12, w15
    lsr w15, w15, #8
    movz w17, #0xFF00, lsl #16
    orr w17, w17, w15, lsl #16
    orr w17, w17, w14, lsl #8
    orr w17, w17, w13
    str w17, [x6, x8, lsl #2]
.Lbm_nx:
    add w7, w7, #1
    b .Lbm_x
.Lbm_ny:
    cmp w4, #0
    b.ge .Lbm_ny_ok
    add x2, x2, #128            // skip whole clipped row (32 * 4B)
.Lbm_ny_ok:
    add w3, w3, #1
    b .Lbm_y
.Lbm_ret:
    ret

// rf_fill_rect(w0=x, w1=y, w2=rw, w3=rh, w4=color)
rf_fill_rect:
    cmp w0, w20
    b.ge .Lfr_ret
    cmp w1, w21
    b.ge .Lfr_ret
    add w5, w0, w2
    add w6, w1, w3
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
    add x4, x4, x2, lsl #3

    mov w5, #0
.Ldc_row:
    cmp w5, #8
    b.ge .Ldc_ret
    add w6, w1, w5
    cmp w6, #0
    b.lt .Ldc_next_row
    cmp w6, w21
    b.ge .Ldc_ret

    ldrb w7, [x4, x5]
    cbz w7, .Ldc_next_row
    mul w8, w6, w22
    add x9, x23, x8, lsl #2

    mov w10, #0
.Ldc_col:
    cmp w10, #8
    b.ge .Ldc_next_row
    mov w11, #0x80
    lsr w11, w11, w10
    tst w7, w11
    b.eq .Ldc_next_col
    add w12, w0, w10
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

    mov w19, w0
    mov w13, w1
    mov x14, x2
    mov w15, w3
    mov w16, w4
    mov w17, #0
.Ldt_loop:
    cmp w17, w16
    b.ge .Ldt_done
    ldrb w2, [x14, x17]
    cbz w2, .Ldt_done
    mov w0, w19
    mov w1, w13
    mov w3, w15
    bl rf_draw_char
    add w19, w19, #8
    add w17, w17, #1
    b .Ldt_loop
.Ldt_done:
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

rf_draw_dl_icon:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov w19, w0
    mov w13, w1
    mov w14, w2

    add w0, w19, #7
    add w1, w13, #2
    mov w2, #4
    mov w3, #8
    mov w4, w14
    bl rf_fill_rect
    add w0, w19, #4
    add w1, w13, #8
    mov w2, #10
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    add w0, w19, #6
    add w1, w13, #10
    mov w2, #6
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    add w0, w19, #8
    add w1, w13, #12
    mov w2, #2
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
    add w0, w19, #2
    add w1, w13, #15
    mov w2, #14
    mov w3, #2
    mov w4, w14
    bl rf_fill_rect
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
    cbz w3, .Lch_l
.Lch_put:
    cmp w3, w2
    b.ge .Lch_l
    strb w4, [x1, x3]
    add w3, w3, #1
    b .Lch_l
.Lch_end:
    strb wzr, [x1, x3]
    ret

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

slug_encode:
    mov w2, #0
.Lse_l:
    ldrb w3, [x0], #1
    cbz w3, .Lse_end
    cmp w3, #' '
    b.ne .Lse_put
    mov w3, #'-'
.Lse_put:
    strb w3, [x1, x2]
    add w2, w2, #1
    cmp w2, #60
    b.lt .Lse_l
.Lse_end:
    strb wzr, [x1, x2]
    ret

make_safe_filename:             // x0=title, x1=dst (max 32 chars alnum/_)
    mov w2, #0
.Lmsf_l:
    ldrb w3, [x0], #1
    cbz w3, .Lmsf_end
    cmp w3, #'0'
    b.lt .Lmsf_dash
    cmp w3, #'9'
    b.le .Lmsf_ok
    cmp w3, #'A'
    b.lt .Lmsf_dash
    cmp w3, #'Z'
    b.le .Lmsf_ok
    cmp w3, #'a'
    b.lt .Lmsf_dash
    cmp w3, #'z'
    b.le .Lmsf_ok
.Lmsf_dash:
    mov w3, #'_'
.Lmsf_ok:
    strb w3, [x1, x2]
    add w2, w2, #1
    cmp w2, #32
    b.lt .Lmsf_l
.Lmsf_end:
    cbnz w2, .Lmsf_nul
    mov w3, #'a'
    strb w3, [x1, x2]
    add w2, w2, #1
.Lmsf_nul:
    strb wzr, [x1, x2]
    ret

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
// Read-Only Data: Keyboard Rows, Strings, Patterns & 8x8 ASCII Bitmap Font
// ============================================================================
.section .rodata
.align 2

pal_sources:
    .word 0xFF40D000
    .word 0xFFFF9020
    .word 0xFF20A0FF
    .word 0xFFE050E0

vkb_row0:           .ascii "1234567890"
vkb_row1:           .ascii "qwertyuiop"
vkb_row2:           .ascii "asdfghjkl"
vkb_row3:           .ascii "zxcvbnm.-"

str_title:          .asciz "NANO APK FINDER"
str_arch:           .asciz "ARM64"
str_tab_search:     .asciz "BUSCAR"
str_tab_downloads:  .asciz "DESCARGAS"
str_hint:           .asciz "Toca aqui para escribir..."
str_go:             .asciz "GO"
str_clr:            .asciz "CLR"
str_v:              .asciz "v"
str_ime:            .asciz "IME"
str_space:          .asciz "ESPACIO"
str_del:            .asciz "DEL"
str_x:              .asciz "X"
str_refresh:        .asciz "ACTUALIZAR"
str_dl_hdr:         .asciz "APKS DESCARGADOS (TAP=INST)"
str_dl_empty:       .asciz "NO HAY APKS DESCARGADOS AUN"
str_kb_tap:         .asciz " KB  [TOCA PARA INSTALAR]"
str_sources:        .asciz "APTOIDE|MALAVIDA|FDROID|UPTO|APKM"
str_ready:          .asciz "TOCA LA BARRA Y USA EL TECLADO"
str_srch_aptoide:   .asciz "BUSCANDO EN APTOIDE..."
str_srch_malavida:  .asciz "BUSCANDO EN MALAVIDA..."
str_srch_fdroid:    .asciz "BUSCANDO EN F-DROID..."
str_srch_uptodown:  .asciz "BUSCANDO EN UPTODOWN..."
str_srch_apkmirror: .asciz "BUSCANDO EN APKMIRROR..."
str_found_pre:      .asciz "ENCONTRADOS "
str_found_post:     .asciz " APKS - TOCA UNO"
str_no_results:     .asciz "SIN RESULTADOS (REVISA RED)"
str_resolving:      .asciz "OBTENIENDO ENLACE APK..."
str_downloading:    .asciz "DESCARGANDO APK..."
str_installing:     .asciz "ABRIENDO INSTALADOR ANDROID..."
str_dl_err:         .asciz "ERROR AL DESCARGAR/INSTALAR"
str_pct_kb:         .asciz "% DL"
str_slash:          .asciz "/"
str_underscore:     .asciz "_"
str_apk_ext:        .asciz ".apk"
str_dl_suffix:      .asciz "/download"
str_dl_suffix_mv:   .asciz "download"
str_fdroid_icon_end:.asciz "/en-US/icon.png"
str_latest:         .asciz "latest"
str_release:        .asciz "release"

src_aptoide:        .asciz "[APTOIDE]"
src_malavida:       .asciz "[MALAVIDA]"
src_fdroid:         .asciz "[F-DROID]"
src_uptodown:       .asciz "[UPTO]"
src_apkmirror:      .asciz "[APKM]"

str_url_aptoide:    .asciz "https://ws75.aptoide.com/api/7/apps/search?query="
str_url_aptoide_end:.asciz "&limit=5"
str_url_malavida:   .asciz "https://www.malavida.com/en/s/"
str_url_fdroid:     .asciz "https://search.f-droid.org/?q="
str_url_fdroid_api: .asciz "https://f-droid.org/api/v1/packages/"
str_url_fdroid_repo:.asciz "https://f-droid.org/repo/"
str_url_uptodown:   .asciz "https://en.uptodown.com/android/search?q="
str_url_apkmirror:  .asciz "https://www.apkmirror.com/?post_type=app_release&searchtype=apk&s="
str_apkm_base:      .asciz "https://www.apkmirror.com"
str_dw_prefix:      .asciz "https://dw.uptodown.com/dwn/"

pat_data_obj:       .asciz "\"data\":{"
pat_json_name:      .asciz "\"name\":\""
pat_json_icon:      .asciz "\"icon\":\""
pat_json_ver:       .asciz "\"vername\":\""
pat_json_path:      .asciz "\"path\":\""
pat_http:           .asciz "http"
pat_mv_soft:        .asciz "https://www.malavida.com/en/soft/"
pat_android_seg:    .asciz "/android/"
pat_mv_icon:        .asciz "https://imag.malavida.com/mvimg/"
pat_mv_dl:          .asciz "https://dl.malavida.com/"
pat_mv_btn:         .asciz "btn-download"
pat_fdroid_pkg:     .asciz "/packages/"
pat_fd_vername:     .asciz "\"versionName\":\""
pat_fd_vercode:     .asciz "\"versionCode\":"
pat_uptodown_href:  .asciz ".en.uptodown.com/android\""
pat_upto_icon:      .asciz "https://img.utdstc.com/icon/"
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
g_active_tab:   .word 0
g_result_cnt:   .word 0
g_dl_cnt:       .word 0
g_scroll_y:     .word 0
g_dl_pct:       .word 0
g_dl_kb:        .word 0
g_tot_kb:       .word 0
g_query_len:    .word 0
g_kb_active:    .word 0
g_vkb_flash:    .word 0
g_touch_down:   .word 0
g_touch_y0:     .word 0
g_scroll_y0:    .word 0
g_drag_dist:    .word 0

.section .note.GNU-stack,"",%progbits
