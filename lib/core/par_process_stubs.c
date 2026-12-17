#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/fail.h>

#ifdef _WIN32
#include <caml/unixsupport.h>
#include <windows.h>

CAMLprim value par_win32_create_pipe(value v_size) {
    CAMLparam1(v_size);
    CAMLlocal3(result, read_fd, write_fd);
    SECURITY_ATTRIBUTES attr;
    HANDLE read_handle = NULL;
    HANDLE write_handle = NULL;
    DWORD size = (DWORD)Int_val(v_size);

    attr.nLength = sizeof(attr);
    attr.lpSecurityDescriptor = NULL;
    attr.bInheritHandle = FALSE;
    if (!CreatePipe(&read_handle, &write_handle, &attr, size)) {
        caml_win32_maperr(GetLastError());
        caml_uerror("pipe", Nothing);
    }

    read_fd = caml_win32_alloc_handle(read_handle);
    write_fd = caml_win32_alloc_handle(write_handle);
    result = caml_alloc_tuple(2);
    Store_field(result, 0, read_fd);
    Store_field(result, 1, write_fd);
    CAMLreturn(result);
}

CAMLprim value par_current_process_id(value v_unit) {
    CAMLparam1(v_unit);
    CAMLreturn(Val_int((intnat)GetCurrentProcessId()));
}

CAMLprim value par_process_is_alive(value v_pid) {
    CAMLparam1(v_pid);
    DWORD pid = (DWORD)(uintnat)Int_val(v_pid);
    if (pid == 0) CAMLreturn(Val_false);

    HANDLE handle = OpenProcess(
        PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, pid);
    if (handle == NULL) {
        DWORD error = GetLastError();
        /* Access denied means the process exists under another account. */
        CAMLreturn(Val_bool(error == ERROR_ACCESS_DENIED));
    }

    DWORD exit_code = 0;
    BOOL ok = GetExitCodeProcess(handle, &exit_code);
    CloseHandle(handle);
    CAMLreturn(Val_bool(ok && exit_code == STILL_ACTIVE));
}
#else
#include <errno.h>
#include <signal.h>
#include <unistd.h>

CAMLprim value par_win32_create_pipe(value v_size) {
    (void)v_size;
    caml_failwith("par_win32_create_pipe is only available on Windows");
}

CAMLprim value par_current_process_id(value v_unit) {
    CAMLparam1(v_unit);
    CAMLreturn(Val_int(getpid()));
}

CAMLprim value par_process_is_alive(value v_pid) {
    CAMLparam1(v_pid);
    pid_t pid = (pid_t)Int_val(v_pid);
    if (pid <= 0) CAMLreturn(Val_false);
    if (kill(pid, 0) == 0) CAMLreturn(Val_true);
    CAMLreturn(Val_bool(errno == EPERM));
}
#endif
