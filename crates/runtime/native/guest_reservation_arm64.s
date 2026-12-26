// The native arm64 process (the macOS notes, F4): the guest range above the system's hole,
// [0x7000000000, 0x17000000000) (1 TiB: how much exec accepts falls with free memory, 3.3 TiB once, 2 TiB another time; libmalloc's regions sit just above 0x7000000000), as an empty, inaccessible segment the kernel maps at exec, before
// libmalloc runs: from macOS 27 on libmalloc puts its regions at random addresses there during
// the process's start (the ISS port's finding), so a reservation made in main() could not get it.
// build.rs pins it (-segaddr, -segprot); mem.rs lets it go just before the guest range is reserved.
.globl _ds_guest_reservation
.zerofill __GUESTRSV,__rsv,_ds_guest_reservation,0x10000000000,14
