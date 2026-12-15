// expect-stdout: fixed variadic ok
// zjit: strict

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
unsafe extern "C" {
    fn pipe(fds: *mut i32) -> i32;
    fn fcntl(fd: i32, command: i32, ...) -> i32;
    fn close(fd: i32) -> i32;
}

fn main() {
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    {
        // Only newly created process-local pipe descriptors; no existing file or state is modified.
        let mut fds = [-1i32; 2];
        assert!(unsafe { pipe(fds.as_mut_ptr()) } == 0);
        const F_GETFD: i32 = 1;
        assert!(unsafe { fcntl(fds[0], F_GETFD) } >= 0);
        assert!(unsafe { fcntl(fds[1], F_GETFD) } >= 0);
        const F_SETFD: i32 = 2;
        const FD_CLOEXEC: i32 = 1;
        assert!(unsafe { fcntl(fds[0], F_SETFD, FD_CLOEXEC) } == 0);
        assert!(unsafe { fcntl(fds[0], F_GETFD) } & FD_CLOEXEC != 0);
        assert!(unsafe { close(fds[0]) } == 0);
        assert!(unsafe { close(fds[1]) } == 0);
    }
    println!("fixed variadic ok");
}
