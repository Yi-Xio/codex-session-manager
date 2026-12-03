#pragma once

#include <windows.h>
#include <processsnapshot.h>

typedef struct {
    HANDLE process;
    HANDLE job;
} CSMWorkerProcess;

static inline BOOL CSMStartWorker(
    const wchar_t *executable, wchar_t *command, wchar_t *environment, const wchar_t *directory,
    HANDLE input, HANDLE output, HANDLE diagnostics, CSMWorkerProcess *worker
) {
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (job == NULL) return FALSE;

    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    limits.BasicLimitInformation.ActiveProcessLimit = 1;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) {
        CloseHandle(job);
        return FALSE;
    }

    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    LPPROC_THREAD_ATTRIBUTE_LIST attributes = HeapAlloc(GetProcessHeap(), 0, size);
    if (attributes == NULL || !InitializeProcThreadAttributeList(attributes, 1, 0, &size)) {
        if (attributes != NULL) HeapFree(GetProcessHeap(), 0, attributes);
        CloseHandle(job);
        return FALSE;
    }

    // Inherit exactly the protocol pipes and the diagnostics sink.
    HANDLE inherited[] = { input, output, diagnostics };
    BOOL started = FALSE;
    if (UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                  inherited, sizeof(inherited), NULL, NULL)) {
        STARTUPINFOEXW startup = {0};
        startup.StartupInfo.cb = sizeof(startup);
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdInput = input;
        startup.StartupInfo.hStdOutput = output;
        startup.StartupInfo.hStdError = diagnostics;
        startup.lpAttributeList = attributes;
        PROCESS_INFORMATION child = {0};
        DWORD flags = CREATE_SUSPENDED | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT;
        if (CreateProcessW(executable, command, NULL, NULL, TRUE, flags, environment, directory,
                           &startup.StartupInfo, &child)) {
            if (AssignProcessToJobObject(job, child.hProcess) && ResumeThread(child.hThread) != (DWORD)-1) {
                worker->process = child.hProcess;
                worker->job = job;
                started = TRUE;
            } else {
                TerminateProcess(child.hProcess, ERROR_ACCESS_DENIED);
                CloseHandle(child.hProcess);
            }
            CloseHandle(child.hThread);
        }
    }
    DeleteProcThreadAttributeList(attributes);
    HeapFree(GetProcessHeap(), 0, attributes);
    if (!started) CloseHandle(job);
    return started;
}
