// cutcheck PATH ROUND MIB
//
// Does macOS mind when a file is cut while it is mapped? Each round makes a file of that
// many MiB and a bit, maps 1 TiB from its beginning on, cuts it, reads behind its new end
// and writes there again. It says each step before it takes it. PATH, PATH.tail and
// PATH.mark are gone afterwards, unless something was wrong.
//
//   1  all of it is on the disk before the cut
//   2  whoever wrote it was killed, and its tail is on no disk yet
//   3  cut in the middle of the page that was just read, and at its edge, 50 times,
//      and written into that very page
//   4  one thread flushes the file all the time, while the other cuts and writes
//   5  killed right after the cut, with the file mapped, and the next one goes on
//   6  cut while another process has it mapped, too, which reads behind the new end
//
// All rounds but 3 go twice: with a tail of 40000 bytes, and with half of the file.
// Each word says where it is in the file, and whether it is from before the cut.

    .build_version macos, 14, 0
    .text

.set PG, 16384
.set BUF, 65536
.set EXTRA, 208608                      // 12 pages and 12000 bytes
.set APPEND, 98304                      // six pages
.set OLD, 1
.set NEW, 2
.set MAKE, 0x602                        // O_RDWR | O_CREAT | O_TRUNC
.set OPEN, 0x202                        // O_RDWR | O_CREAT

    .zerofill __DATA,__bss,v_path,8,3
    .zerofill __DATA,__bss,v_tail,1024,3
    .zerofill __DATA,__bss,v_mark,1024,3
    .zerofill __DATA,__bss,v_size,8,3
    .zerofill __DATA,__bss,v_cut,8,3
    .zerofill __DATA,__bss,v_end,8,3
    .zerofill __DATA,__bss,v_window,8,3
    .zerofill __DATA,__bss,v_holes,8,3
    .zerofill __DATA,__bss,v_step,8,3   // where the number is that all processes share
    .zerofill __DATA,__bss,v_thread,8,3
    .zerofill __DATA,__bss,v_fd,8,3
    .zerofill __DATA,__bss,v_stop,8,3
    .zerofill __DATA,__bss,v_begun,8,3
    .zerofill __DATA,__bss,v_flushes,8,3
    .zerofill __DATA,__bss,v_round,8,3

.macro FN name
    .p2align 2
\name:
    stp     x29, x30, [sp, #-64]!
    mov     x29, sp
    stp     x19, x20, [sp, #16]
    stp     x21, x22, [sp, #32]
    stp     x23, x24, [sp, #48]
.endm

.macro OUT
    ldp     x19, x20, [sp, #16]
    ldp     x21, x22, [sp, #32]
    ldp     x23, x24, [sp, #48]
    ldp     x29, x30, [sp], #64
    ret
.endm

.macro AT reg, name
    adrp    \reg, \name@PAGE
    add     \reg, \reg, \name@PAGEOFF
.endm

.macro GET reg, name
    adrp    \reg, \name@PAGE
    ldr     \reg, [\reg, \name@PAGEOFF]
.endm

// Through x9
.macro PUT reg, name
    adrp    x9, \name@PAGE
    str     \reg, [x9, \name@PAGEOFF]
.endm

.macro WORDS text
    adr     x0, 1f
    b       2f
1:  .asciz  "\text"
    .p2align 2
2:
.endm

.macro SAY text
    WORDS   "\text"
    bl      say
.endm

// Behind a call: w0 is below 0 when it failed
.macro FINE text
    tbz     w0, #31, 3f
    WORDS   "\text"
    bl      fail
3:
.endm

// Behind a cmp
.macro SAME text
    b.eq    3f
    WORDS   "\text"
    bl      fail
3:
.endm

.macro LOOK from, to, salt
    mov     x0, \from
    mov     x1, \to
    mov     x2, #\salt
    bl      look
.endm

.macro MIX reg
    movz    \reg, #0x7c15
    movk    \reg, #0x7f4a, lsl #16
    movk    \reg, #0x79b9, lsl #32
    movk    \reg, #0x9e37, lsl #48
.endm

// ----------------------------------------------------------------- saying

    .p2align 2
put:
    mov     x1, x0
    mov     x2, #0
Lput_next:
    ldrb    w9, [x1, x2]
    cbz     w9, Lput_out
    add     x2, x2, #1
    b       Lput_next
Lput_out:
    mov     x0, #1
    b       _write

    .p2align 2
put_number:
    stp     x29, x30, [sp, #-48]!
    mov     x29, sp
    add     x1, sp, #47
    strb    wzr, [x1]
    mov     x9, #10
Lnumber_next:
    udiv    x10, x0, x9
    msub    x11, x10, x9, x0
    add     w11, w11, #48
    strb    w11, [x1, #-1]!
    mov     x0, x10
    cbnz    x0, Lnumber_next
    mov     x0, x1
    bl      put
    ldp     x29, x30, [sp], #48
    ret

    FN      put_line
    WORDS   "\n"
    bl      put
    OUT

// say(text): the next step
    FN      say
    mov     x19, x0
    GET     x9, v_step
    ldr     x0, [x9]
    add     x0, x0, #1
    str     x0, [x9]
    bl      put_number
    WORDS   " "
    bl      put
    mov     x0, x19
    bl      put
    bl      put_line
    OUT

// fail(text): says it with errno, and ends
    .p2align 2
fail:
    mov     x19, x0
    bl      ___error
    ldrsw   x1, [x0]
    mov     x0, x19

// fail_at(text, number)
fail_at:
    mov     x19, x0
    mov     x20, x1
    WORDS   "WRONG: "
    bl      put
    mov     x0, x19
    bl      put
    WORDS   " "
    bl      put
    mov     x0, x20
    bl      put_number
    bl      put_line
    mov     w0, #1
    bl      __exit

// ----------------------------------------------------------------- the window

// A page of the window that the file doesn't have becomes one of zeros.
    FN      on_bus
    ldr     x19, [x1, #24]              // si_addr
    and     x19, x19, #0xffffffffffffc000
    GET     x9, v_window
    cbz     x9, Lbus_other
    sub     x10, x19, x9
    lsr     x10, x10, #40
    cbnz    x10, Lbus_other
    GET     x10, v_holes
    add     x10, x10, #1
    PUT     x10, v_holes
    mov     x11, #20000
    cmp     x10, x11
    b.hi    Lbus_other                  // it comes back for ever
    mov     x0, x19
    mov     x1, #PG
    mov     x2, #1
    mov     x3, #0x1012                 // PRIVATE | FIXED | ANON
    mov     x4, #-1
    mov     x5, #0
    bl      _mmap
    cmp     x0, x19
    b.ne    Lbus_other
    OUT
Lbus_other:
    WORDS   "WRONG: a page that can't be read, and not one behind the end\n"
    bl      put
    mov     w0, #3
    bl      __exit

// file_open(path, flags) -> fd
    .p2align 2
file_open:
    sub     sp, sp, #32
    stp     x29, x30, [sp, #16]
    add     x29, sp, #16
    mov     x9, #0x180                  // 0600
    str     x9, [sp]
    bl      _open
    FINE    "open"
    ldp     x29, x30, [sp, #16]
    add     sp, sp, #32
    ret

// full(fd): F_FULLFSYNC
    .p2align 2
full:
    sub     sp, sp, #32
    stp     x29, x30, [sp, #16]
    add     x29, sp, #16
    str     xzr, [sp]
    mov     w1, #51
    bl      _fcntl
    FINE    "F_FULLFSYNC"
    ldp     x29, x30, [sp, #16]
    add     sp, sp, #32
    ret

// window_open() -> fd
    FN      window_open
    GET     x0, v_path
    mov     x1, #OPEN
    bl      file_open
    mov     x19, x0
    mov     x4, x0
    mov     x0, #0
    mov     x1, #0x10000000000          // 1 TiB
    mov     x2, #1
    mov     x3, #1                      // SHARED
    mov     x5, #0
    bl      _mmap
    cmn     x0, #1
    cset    w9, ne
    cmp     w9, #1
    SAME    "mmap of 1 TiB"
    PUT     x0, v_window
    mov     x0, x19
    OUT

// window_close(fd)
    FN      window_close
    mov     x19, x0
    GET     x0, v_window
    mov     x1, #0x10000000000
    bl      _munmap
    FINE    "munmap"
    PUT     xzr, v_window
    mov     x0, x19
    bl      _close
    FINE    "close"
    OUT

// window_back(fd): the pages from CUT to END show the file again
    FN      window_back
    mov     x4, x0
    GET     x19, v_cut
    and     x19, x19, #0xffffffffffffc000
    GET     x20, v_end
    mov     x9, #(PG - 1)
    add     x20, x20, x9
    and     x20, x20, #0xffffffffffffc000
    GET     x21, v_window
    add     x21, x21, x19
    mov     x0, x21
    sub     x1, x20, x19
    mov     x2, #1
    mov     x3, #0x11                   // SHARED | FIXED
    mov     x5, x19
    bl      _mmap
    cmp     x0, x21
    SAME    "mmap of those pages"
    OUT

// size_is(fd, bytes)
    FN      size_is
    mov     x19, x1
    mov     x1, #0
    mov     w2, #2
    bl      _lseek
    cmp     x0, x19
    SAME    "the file has another length"
    OUT

// look(from, to, salt): are these the words, seen through the window?
    .p2align 2
look:
    GET     x9, v_window
    MIX     x13
Llook_next:
    cmp     x0, x1
    b.hs    Llook_done
    ldr     x10, [x9, x0]
    add     x11, x0, x2
    mul     x11, x11, x13
    cmp     x10, x11
    b.ne    Llook_wrong
    add     x0, x0, #8
    b       Llook_next
Llook_done:
    ret
Llook_wrong:
    mov     x1, x0
    WORDS   "another word in the window, at"
    b       fail_at

// touch(): reads one word of each page behind the new end, of at most 200
//   x19 at   x20 to   x21 window   x22 those that still have something   x23 left
    FN      touch
    mov     x9, #(PG - 1)
    GET     x19, v_cut
    add     x19, x19, x9
    and     x19, x19, #0xffffffffffffc000
    GET     x20, v_size
    add     x20, x20, x9
    and     x20, x20, #0xffffffffffffc000
    GET     x21, v_window
    mov     x22, #0
    mov     x23, #200
Ltouch_next:
    cmp     x19, x20
    b.hs    Ltouch_done
    cbz     x23, Ltouch_done
    ldr     x9, [x21, x19]
    cmp     x9, #0
    cinc    x22, x22, ne
    add     x19, x19, #PG
    sub     x23, x23, #1
    b       Ltouch_next
Ltouch_done:
    WORDS   "  pages that were gone: "
    bl      put
    GET     x0, v_holes
    bl      put_number
    WORDS   ", pages with old words: "
    bl      put
    mov     x0, x22
    bl      put_number
    bl      put_line
    PUT     xzr, v_holes
    OUT

// ----------------------------------------------------------------- the files

// fill(fd, from, to, salt): writes these words, from the stack
//   x19 fd   x20 at   x21 to   x22 salt   x23 how many bytes now
    FN      fill
    sub     sp, sp, #16, lsl #12
    mov     x19, x0
    mov     x20, x1
    mov     x21, x2
    mov     x22, x3
Lfill_next:
    subs    x23, x21, x20
    b.ls    Lfill_done
    mov     x9, #BUF
    cmp     x23, x9
    csel    x23, x23, x9, lo
    MIX     x13
    mov     x10, sp
    mov     x11, #0
Lfill_word:
    add     x12, x20, x11
    add     x12, x12, x22
    mul     x12, x12, x13
    str     x12, [x10, x11]
    add     x11, x11, #8
    cmp     x11, x23
    b.lo    Lfill_word
    mov     x0, x19
    mov     x1, sp
    mov     x2, x23
    mov     x3, x20
    bl      _pwrite
    cmp     x0, x23
    SAME    "pwrite"
    add     x20, x20, x23
    b       Lfill_next
Lfill_done:
    add     sp, sp, #16, lsl #12
    OUT

// file_cut(fd, bytes)
    FN      file_cut
    bl      _ftruncate
    FINE    "ftruncate"
    OUT

// make(): a file with SIZE bytes, all on the disk
    FN      make
    SAY     "make a file, and flush it"
    GET     x0, v_path
    mov     x1, #MAKE
    bl      file_open
    mov     x19, x0
    mov     x1, #0
    GET     x2, v_size
    mov     x3, #OLD
    bl      fill
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      _close
    FINE    "close"
    OUT

// save_tail(): what is from CUT to SIZE goes into a second file, through the stack
//   x19 fd   x20 cut   x21 size   x22 window   x23 at   x24 how many bytes now
    FN      save_tail
    sub     sp, sp, #16, lsl #12
    AT      x0, v_tail
    mov     x1, #MAKE
    bl      file_open
    mov     x19, x0
    GET     x20, v_cut
    GET     x21, v_size
    GET     x22, v_window
    mov     x23, x20
Lsave_next:
    subs    x24, x21, x23
    b.ls    Lsave_done
    mov     x9, #BUF
    cmp     x24, x9
    csel    x24, x24, x9, lo
    add     x9, x22, x23
    mov     x10, sp
    mov     x11, #0
Lsave_word:
    ldr     x12, [x9, x11]
    str     x12, [x10, x11]
    add     x11, x11, #8
    cmp     x11, x24
    b.lo    Lsave_word
    mov     x0, x19
    mov     x1, sp
    mov     x2, x24
    sub     x3, x23, x20
    bl      _pwrite
    cmp     x0, x24
    SAME    "pwrite of the tail"
    add     x23, x23, x24
    b       Lsave_next
Lsave_done:
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      _close
    FINE    "close"
    add     sp, sp, #16, lsl #12
    OUT

// mark(): where it is going to be cut, in a third file
    FN      mark
    sub     sp, sp, #64
    AT      x0, v_mark
    mov     x1, #OPEN
    bl      file_open
    mov     x19, x0
    GET     x9, v_cut
    stp     x9, x9, [sp]
    stp     x9, x9, [sp, #16]
    stp     x9, x9, [sp, #32]
    stp     x9, x9, [sp, #48]
    mov     x1, sp
    mov     x2, #64
    mov     x3, #0
    bl      _pwrite
    cmp     x0, #64
    SAME    "pwrite of the mark"
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      _close
    FINE    "close"
    add     sp, sp, #64
    OUT

// ----------------------------------------------------------------- the rounds

// cut_there(): what a log does with a torn tail
//   x19 fd   x20 cut   x21 size   x22 end
    FN      cut_there
    GET     x20, v_cut
    GET     x21, v_size
    GET     x22, v_end
    SAY     "open it, and map 1 TiB from its beginning on"
    bl      window_open
    mov     x19, x0
    SAY     "read it to its end"
    LOOK    #0, x21, OLD
    SAY     "write its tail to a second file, and flush that"
    bl      save_tail
    SAY     "write the mark, and flush it"
    bl      mark
    SAY     "cut the file"
    mov     x0, x19
    mov     x1, x20
    bl      file_cut
    SAY     "flush the cut"
    mov     x0, x19
    bl      full
    SAY     "read behind the new end"
    bl      touch
    SAY     "read all that is left"
    LOOK    #0, x20, OLD
    SAY     "write there again, from the stack"
    mov     x0, x19
    mov     x1, x20
    mov     x2, x22
    mov     x3, #NEW
    bl      fill
    SAY     "map those pages of the file again"
    mov     x0, x19
    bl      window_back
    SAY     "read the new words through the window"
    LOOK    x20, x22, NEW
    and     x9, x20, #0xffffffffffffc000
    LOOK    x9, x20, OLD
    SAY     "flush it, and close it"
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      window_close
    OUT

// again(): old words up to CUT, new ones up to END, and nothing behind that
    FN      again
    GET     x20, v_cut
    GET     x21, v_end
    SAY     "open it anew, and read all of it"
    bl      window_open
    mov     x19, x0
    mov     x1, x21
    bl      size_is
    LOOK    #0, x20, OLD
    LOOK    x20, x21, NEW
    mov     x0, x19
    bl      window_close
    OUT

// child(routine, status): another process does this, and ends like that
    FN      child
    mov     x19, x0
    mov     x20, x1
    bl      _fork
    FINE    "fork"
    cbnz    w0, Lchild_wait
    blr     x19
    mov     w0, #0
    bl      __exit
Lchild_wait:
    mov     x1, x20
    bl      child_ends
    OUT

// child_ends(process, status): waits for it, and it has to end like that
    FN      child_ends
    mov     x20, x1
    sub     sp, sp, #16
    str     xzr, [sp]
    mov     x1, sp
    mov     w2, #0
    bl      _waitpid
    FINE    "waitpid"
    ldr     w9, [sp]
    add     sp, sp, #16
    cmp     w9, w20
    SAME    "the other process ended in another way"
    OUT

// killed(): SIGKILL, now
    FN      killed
    bl      _getpid
    mov     w1, #9
    bl      _kill
    WORDS   "still here after SIGKILL"
    bl      fail

    FN      round_1
    bl      make
    bl      cut_there
    bl      again
    OUT

    FN      writer
    SAY     "another process writes a file, and is killed before it flushes the tail"
    GET     x0, v_path
    mov     x1, #MAKE
    bl      file_open
    mov     x19, x0
    mov     x1, #0
    GET     x2, v_cut
    mov     x3, #OLD
    bl      fill
    mov     x0, x19
    bl      full
    mov     x0, x19
    GET     x1, v_cut
    GET     x2, v_size
    mov     x3, #OLD
    bl      fill
    bl      killed

    FN      round_2
    AT      x0, writer
    mov     x1, #9
    bl      child
    bl      cut_there
    bl      again
    OUT

//   x19 fd   x20 the last page   x21 how often yet   x22 where it is cut   x23 size
//   x24 where the new words end
    FN      round_3
    bl      make
    SAY     "open it, and map 1 TiB from its beginning on"
    bl      window_open
    mov     x19, x0
    GET     x23, v_size
    and     x20, x23, #0xffffffffffffc000
    mov     x21, #0
    SAY     "read the last pages, cut in the last one, write into it, read it: 50 times"
Lthree_next:
    sub     x9, x20, #(3 * PG)
    LOOK    x9, x23, OLD
    mov     x22, x20                    // each second time at the edge
    tbnz    x21, #0, Lthree_cut
    mov     x9, #232
    mul     x9, x21, x9
    add     x9, x9, #88
    add     x22, x20, x9
Lthree_cut:
    mov     x0, x19
    mov     x1, x22
    bl      file_cut
    tbz     x21, #1, Lthree_write
    mov     x0, x19
    bl      full
Lthree_write:
    add     x24, x22, #3000
    mov     x0, x19
    mov     x1, x22
    mov     x2, x24
    mov     x3, #NEW
    bl      fill
    sub     x9, x20, #PG
    LOOK    x9, x22, OLD
    LOOK    x22, x24, NEW
    mov     x0, x19
    mov     x1, x24
    bl      size_is
    mov     x0, x19
    mov     x1, x22
    bl      file_cut
    mov     x0, x19
    mov     x1, x22
    mov     x2, x23
    mov     x3, #OLD
    bl      fill
    add     x21, x21, #1
    cmp     x21, #50
    b.lo    Lthree_next
    SAY     "read all of it, flush it, and close it"
    LOOK    #0, x23, OLD
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      window_close
    SAY     "open it anew, and read all of it"
    bl      window_open
    mov     x19, x0
    mov     x1, x23
    bl      size_is
    LOOK    #0, x23, OLD
    mov     x0, x19
    bl      window_close
    OUT

// The other thread of round 4
    FN      flusher
    AT      x19, v_begun
    AT      x20, v_stop
    mov     x21, #0
    mov     x22, #1
Lflusher_next:
    ldar    x9, [x20]
    cbnz    x9, Lflusher_done
    stlr    x22, [x19]
    GET     x0, v_fd
    bl      full
    stlr    xzr, [x19]
    add     x21, x21, #1
    b       Lflusher_next
Lflusher_done:
    PUT     x21, v_flushes
    mov     x0, #0
    OUT

// cut_under(fd): cuts at CUT while the other thread is in its flush
    FN      cut_under
    mov     x19, x0
    AT      x20, v_begun
Lunder_wait:
    ldar    x9, [x20]
    cbnz    x9, Lunder_cut
    bl      _sched_yield
    b       Lunder_wait
Lunder_cut:
    mov     x0, x19
    GET     x1, v_cut
    bl      file_cut
    OUT

//   x19 fd   x20 cut   x21 size   x22 end   x23 how often still
    FN      round_4
    bl      make
    GET     x20, v_cut
    GET     x21, v_size
    GET     x22, v_end
    SAY     "open it, and map 1 TiB from its beginning on"
    bl      window_open
    mov     x19, x0
    PUT     x19, v_fd
    PUT     xzr, v_stop
    SAY     "another thread begins to flush it, again and again"
    AT      x0, v_thread
    mov     x1, #0
    AT      x2, flusher
    mov     x3, #0
    bl      _pthread_create
    cmp     w0, #0
    SAME    "pthread_create"
    SAY     "meanwhile: read the tail, cut it off, write new words, read them"
    mov     x23, #40
    mov     x9, #0x1000000
    cmp     x21, x9
    b.lo    Lfour_next
    mov     x23, #4
Lfour_next:
    LOOK    x20, x21, OLD
    mov     x0, x19
    bl      cut_under
    mov     x0, x19
    mov     x1, x20
    mov     x2, x22
    mov     x3, #NEW
    bl      fill
    LOOK    x20, x22, NEW
    subs    x23, x23, #1
    b.eq    Lfour_done
    mov     x0, x19
    bl      cut_under
    mov     x0, x19
    mov     x1, x20
    mov     x2, x21
    mov     x3, #OLD
    bl      fill
    b       Lfour_next
Lfour_done:
    SAY     "wait for the other thread"
    mov     x10, #1
    AT      x9, v_stop
    stlr    x10, [x9]
    GET     x0, v_thread
    mov     x1, #0
    bl      _pthread_join
    cmp     w0, #0
    SAME    "pthread_join"
    WORDS   "  flushes: "
    bl      put
    GET     x0, v_flushes
    bl      put_number
    bl      put_line
    SAY     "flush it, and close it"
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      window_close
    bl      again
    OUT

    FN      cutter
    bl      make
    SAY     "another process opens it, maps it and reads it"
    bl      window_open
    mov     x19, x0
    GET     x9, v_size
    LOOK    #0, x9, OLD
    SAY     "it cuts the file, and is killed at once"
    mov     x0, x19
    GET     x1, v_cut
    bl      file_cut
    bl      killed

//   x19 fd   x20 cut   x21 end
    FN      round_5
    GET     x20, v_cut
    GET     x21, v_end
    AT      x0, cutter
    mov     x1, #9
    bl      child
    SAY     "open it, and map 1 TiB from its beginning on"
    bl      window_open
    mov     x19, x0
    mov     x1, x20
    bl      size_is
    SAY     "read all that is left"
    LOOK    #0, x20, OLD
    SAY     "write behind it, from the stack"
    mov     x0, x19
    mov     x1, x20
    mov     x2, x21
    mov     x3, #NEW
    bl      fill
    SAY     "read the new words through the window"
    LOOK    x20, x21, NEW
    SAY     "flush it, and close it"
    mov     x0, x19
    bl      full
    mov     x0, x19
    bl      window_close
    bl      again
    OUT

// Two processes that take turns. The number of the turn is behind the one of the step.

// turn_is(number): from now on
    .p2align 2
turn_is:
    GET     x9, v_step
    add     x9, x9, #8
    stlr    x0, [x9]
    ret

// turn_wait(number): until it is that far, but a minute at most
//   x19 number   x20 how often still
    FN      turn_wait
    mov     x19, x0
    mov     x20, #60000
Lturn_look:
    GET     x9, v_step
    add     x9, x9, #8
    ldar    x9, [x9]
    cmp     x9, x19
    b.hs    Lturn_come
    mov     w0, #1000
    bl      _usleep
    subs    x20, x20, #1
    b.ne    Lturn_look
    cmp     x20, #1
    SAME    "the other process doesn't answer"
Lturn_come:
    OUT

// second(): has the file mapped while the other one cuts it
//   x19 fd   x20 cut   x21 size   x22 end
    FN      second
    GET     x20, v_cut
    GET     x21, v_size
    GET     x22, v_end
    SAY     "another process opens it, maps 1 TiB from its beginning on, and reads it"
    bl      window_open
    mov     x19, x0
    LOOK    #0, x21, OLD
    mov     x0, #1
    bl      turn_is
    mov     x0, #2
    bl      turn_wait
    SAY     "the other process reads behind the new end, and all that is left"
    bl      touch
    LOOK    #0, x20, OLD
    mov     x0, #3
    bl      turn_is
    mov     x0, #4
    bl      turn_wait
    SAY     "the other process maps those pages again, and reads the new words"
    mov     x0, x19
    bl      window_back
    LOOK    #0, x20, OLD
    LOOK    x20, x22, NEW
    mov     x0, x19
    bl      window_close
    OUT

//   x19 fd   x20 cut   x21 size   x22 end   x23 the other process
    FN      round_6
    bl      make
    GET     x20, v_cut
    GET     x21, v_size
    GET     x22, v_end
    mov     x0, #0
    bl      turn_is
    bl      _fork
    FINE    "fork"
    cbnz    w0, Lsix_first
    bl      second
    mov     w0, #0
    bl      __exit
Lsix_first:
    mov     w23, w0
    mov     x0, #1
    bl      turn_wait
    SAY     "open it, map it, and read it to its end"
    bl      window_open
    mov     x19, x0
    LOOK    #0, x21, OLD
    SAY     "cut the file while both have it mapped, and flush the cut"
    mov     x0, x19
    mov     x1, x20
    bl      file_cut
    mov     x0, x19
    bl      full
    mov     x0, #2
    bl      turn_is
    mov     x0, #3
    bl      turn_wait
    SAY     "write there again, from the stack, read it, and flush it"
    mov     x0, x19
    mov     x1, x20
    mov     x2, x22
    mov     x3, #NEW
    bl      fill
    LOOK    x20, x22, NEW
    mov     x0, x19
    bl      full
    mov     x0, #4
    bl      turn_is
    mov     x0, x23
    mov     x1, #0
    bl      child_ends
    SAY     "close it"
    mov     x0, x19
    bl      window_close
    bl      again
    OUT

// ----------------------------------------------------------------- the beginning

// joined(to, from, end)
    .p2align 2
joined:
    ldrb    w9, [x1], #1
    cbz     w9, Ljoined_end
    strb    w9, [x0], #1
    b       joined
Ljoined_end:
    ldrb    w9, [x2], #1
    strb    w9, [x0], #1
    cbnz    w9, Ljoined_end
    ret

// number(text) -> number
    .p2align 2
number:
    mov     x1, #0
    mov     x10, #10
Lnumber_digit:
    ldrb    w9, [x0], #1
    sub     w9, w9, #48
    cmp     w9, #9
    b.hi    Lnumber_done
    madd    x1, x1, x10, x9
    b       Lnumber_digit
Lnumber_done:
    mov     x0, x1
    ret

// turn(tail): one round with a tail of that many bytes
    FN      turn
    and     x0, x0, #0xfffffffffffffff8
    GET     x10, v_size
    sub     x10, x10, x0
    PUT     x10, v_cut
    mov     x11, #APPEND
    add     x10, x10, x11
    PUT     x10, v_end
    GET     x9, v_round
    blr     x9
    OUT

    .globl  _main
    FN      _main
    cmp     w0, #4
    b.ne    Lmain_usage
    mov     x19, x1
    ldr     x20, [x19, #8]
    PUT     x20, v_path
    WORDS   ".tail"
    mov     x2, x0
    AT      x0, v_tail
    mov     x1, x20
    bl      joined
    WORDS   ".mark"
    mov     x2, x0
    AT      x0, v_mark
    mov     x1, x20
    bl      joined
    ldr     x0, [x19, #24]
    bl      number
    lsl     x0, x0, #20
    mov     x9, #(EXTRA & 0xffff)
    movk    x9, #(EXTRA >> 16), lsl #16
    add     x0, x0, x9
    PUT     x0, v_size
    ldr     x0, [x19, #16]
    bl      number
    mov     x21, x0

    mov     x0, #0
    mov     x1, #PG
    mov     x2, #3
    mov     x3, #0x1001                 // SHARED | ANON
    mov     x4, #-1
    mov     x5, #0
    bl      _mmap
    cmn     x0, #1
    b.eq    Lmain_usage
    PUT     x0, v_step
    bl      _getpagesize
    mov     w9, #PG
    cmp     w0, w9
    SAME    "pages of another size"

    sub     sp, sp, #16
    AT      x9, on_bus
    str     x9, [sp]
    str     wzr, [sp, #8]
    mov     w9, #0x40                   // SA_SIGINFO
    str     w9, [sp, #12]
    mov     w0, #10                     // SIGBUS
    mov     x1, sp
    mov     x2, #0
    bl      _sigaction
    FINE    "sigaction"
    add     sp, sp, #16

    cmp     x21, #3
    b.eq    Lmain_three
    AT      x9, round_1
    cmp     x21, #1
    b.eq    Lmain_turns
    AT      x9, round_2
    cmp     x21, #2
    b.eq    Lmain_turns
    AT      x9, round_4
    cmp     x21, #4
    b.eq    Lmain_turns
    AT      x9, round_5
    cmp     x21, #5
    b.eq    Lmain_turns
    AT      x9, round_6
    cmp     x21, #6
    b.ne    Lmain_usage
Lmain_turns:
    mov     x10, x9
    PUT     x10, v_round
    mov     x0, #40000
    bl      turn
    GET     x0, v_size
    lsr     x0, x0, #1
    bl      turn
    b       Lmain_done
Lmain_three:
    bl      round_3
Lmain_done:
    SAY     "put it all away"
    GET     x0, v_path
    bl      _unlink
    FINE    "unlink"
    AT      x0, v_tail                  // not every round has these two
    bl      _unlink
    AT      x0, v_mark
    bl      _unlink
    WORDS   "all is well\n"
    bl      put
    mov     w0, #0
    OUT
Lmain_usage:
    WORDS   "cutcheck PATH ROUND MIB, with a ROUND from 1 to 6\n"
    bl      put
    mov     w0, #2
    OUT
