#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <caml/fail.h>

#ifdef _WIN32
#include <caml/unixsupport.h>
#include <windows.h>
#include <tlhelp32.h>
#include <stdlib.h>

typedef struct {
    DWORD pid;
    DWORD ppid;
} par_proc_entry;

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

CAMLprim value par_win32_terminate_descendants(value v_pid) {
    CAMLparam1(v_pid);
    DWORD root = (DWORD)(uintnat)Int_val(v_pid);
    if (root == 0) CAMLreturn(Val_unit);

    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) CAMLreturn(Val_unit);

    size_t cap = 128;
    size_t n = 0;
    par_proc_entry *entries = malloc(cap * sizeof(*entries));
    if (entries == NULL) {
        CloseHandle(snap);
        CAMLreturn(Val_unit);
    }

    PROCESSENTRY32 pe;
    pe.dwSize = sizeof(pe);
    BOOL ok = Process32First(snap, &pe);
    while (ok) {
        if (n == cap) {
            size_t new_cap = cap * 2;
            par_proc_entry *grown =
                realloc(entries, new_cap * sizeof(*entries));
            if (grown == NULL) break;
            entries = grown;
            cap = new_cap;
        }
        entries[n].pid = pe.th32ProcessID;
        entries[n].ppid = pe.th32ParentProcessID;
        n++;
        ok = Process32Next(snap, &pe);
    }
    CloseHandle(snap);

    for (size_t i = 0; i < n; i++) {
        DWORD pid = entries[i].pid;
        if (pid == 0 || pid == root) continue;
        DWORD cur = pid;
        int is_descendant = 0;
        for (int depth = 0; depth < 4096; depth++) {
            DWORD parent = 0;
            for (size_t j = 0; j < n; j++) {
                if (entries[j].pid == cur) {
                    parent = entries[j].ppid;
                    break;
                }
            }
            if (parent == root) {
                is_descendant = 1;
                break;
            }
            if (parent == 0 || parent == cur) break;
            cur = parent;
        }
        if (is_descendant) {
            HANDLE h = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
            if (h != NULL) {
                TerminateProcess(h, 1);
                CloseHandle(h);
            }
        }
    }
    free(entries);
    CAMLreturn(Val_unit);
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

CAMLprim value par_win32_terminate_descendants(value v_pid) {
    (void)v_pid;
    caml_failwith("par_win32_terminate_descendants is only available on Windows");
}
#endif
