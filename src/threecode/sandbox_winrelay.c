/*
 * sandwall-relay: minimal zero-DLL Windows launcher for the sandwall user.
 *
 * Spawned via CreateProcessWithLogonW as the dedicated `sandwall` user:
 *   sandwall-relay.exe <pipeName> <allowGroupSid>
 *
 * Reads the verbatim child command line from environment variable NIMBOX_CMD
 * and semicolon-separated disabled slot SIDs from NIMBOX_DISABLE_SIDS,
 * opens <pipeName> as inheritable stdout+stderr while still unrestricted,
 * builds a WRITE_RESTRICTED token disabling all other slot groups and
 * restricting writes to [sandwall, allowGroupSid, Everyone, RESTRICTED, logonSid],
 * sets TokenDefaultDacl so newly created objects/pipes grant [sandwall, allowGroupSid,
 * SYSTEM, logonSid], spawns the target via CreateProcessAsUserW, and exits with
 * the target's exit code.
 *
 * Build (MinGW64, zero external DLLs):
 *   x86_64-w64-mingw32-gcc -O2 -s -municode -o sandwall-relay.exe sandbox_winrelay.c -ladvapi32
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <sddl.h>
#include <aclapi.h>
#include <stdlib.h>
#include <string.h>

#ifndef WRITE_RESTRICTED
#define WRITE_RESTRICTED 0x8
#endif
#ifndef SE_GROUP_LOGON_ID
#define SE_GROUP_LOGON_ID 0xC0000000UL
#endif

static void writePipeStr(HANDLE hPipe, const char *s) {
  if (hPipe == INVALID_HANDLE_VALUE || !s) return;
  DWORD written = 0;
  WriteFile(hPipe, s, (DWORD)strlen(s), &written, NULL);
}

static void writePipeErr(HANDLE hPipe, const char *msg, DWORD err) {
  char buf[256];
  int pos = 0;
  const char *p = msg;
  while (*p && pos < 200) buf[pos++] = *p++;
  const char *tag = " (err=";
  while (*tag && pos < 215) buf[pos++] = *tag++;
  char num[32];
  int n = 0;
  DWORD v = err;
  if (v == 0) {
    num[n++] = '0';
  } else {
    while (v > 0 && n < 30) {
      num[n++] = (char)('0' + (v % 10));
      v /= 10;
    }
  }
  while (n > 0 && pos < 250) buf[pos++] = num[--n];
  if (pos < 253) {
    buf[pos++] = ')';
    buf[pos++] = '\n';
    buf[pos] = '\0';
  }
  writePipeStr(hPipe, buf);
}

static PSID copySidAlloc(PSID src) {
  if (!src) return NULL;
  DWORD len = GetLengthSid(src);
  if (len == 0) return NULL;
  PSID dst = (PSID)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, len);
  if (!dst) return NULL;
  if (!CopySid(len, dst, src)) {
    HeapFree(GetProcessHeap(), 0, dst);
    return NULL;
  }
  return dst;
}

static PSID getTokenUserSid(HANDLE hTok) {
  DWORD need = 0;
  GetTokenInformation(hTok, TokenUser, NULL, 0, &need);
  if (need == 0) return NULL;
  TOKEN_USER *tu = (TOKEN_USER *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, need);
  if (!tu) return NULL;
  PSID res = NULL;
  if (GetTokenInformation(hTok, TokenUser, tu, need, &need)) {
    res = copySidAlloc(tu->User.Sid);
  }
  HeapFree(GetProcessHeap(), 0, tu);
  return res;
}

static PSID getTokenLogonSid(HANDLE hTok) {
  DWORD need = 0;
  GetTokenInformation(hTok, TokenGroups, NULL, 0, &need);
  if (need == 0) return NULL;
  TOKEN_GROUPS *tg = (TOKEN_GROUPS *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, need);
  if (!tg) return NULL;
  PSID res = NULL;
  if (GetTokenInformation(hTok, TokenGroups, tg, need, &need)) {
    for (DWORD i = 0; i < tg->GroupCount; i++) {
      if ((tg->Groups[i].Attributes & SE_GROUP_LOGON_ID) == SE_GROUP_LOGON_ID) {
        res = copySidAlloc(tg->Groups[i].Sid);
        break;
      }
    }
  }
  HeapFree(GetProcessHeap(), 0, tg);
  return res;
}

static WCHAR *readEnvWide(const WCHAR *name) {
  DWORD need = GetEnvironmentVariableW(name, NULL, 0);
  if (need == 0) return NULL;
  WCHAR *buf = (WCHAR *)HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY,
                                  (SIZE_T)(need + 1) * sizeof(WCHAR));
  if (!buf) return NULL;
  DWORD got = GetEnvironmentVariableW(name, buf, need);
  if (got == 0) {
    HeapFree(GetProcessHeap(), 0, buf);
    return NULL;
  }
  buf[got] = L'\0';
  return buf;
}

static void initEaSid(EXPLICIT_ACCESS_W *ea, PSID sid) {
  ZeroMemory(ea, sizeof(*ea));
  ea->grfAccessPermissions = GENERIC_ALL;
  ea->grfAccessMode = GRANT_ACCESS;
  ea->grfInheritance = NO_INHERITANCE;
  ea->Trustee.TrusteeForm = TRUSTEE_IS_SID;
  ea->Trustee.TrusteeType = TRUSTEE_IS_UNKNOWN;
  ea->Trustee.ptstrName = (LPWSTR)sid;
}

int wmain(int argc, WCHAR **argv) {
  if (argc < 3) return 90;

  const WCHAR *pipeName = argv[1];
  const WCHAR *allowSidStr = argv[2];
  WCHAR *disableListStr = readEnvWide(L"NIMBOX_DISABLE_SIDS");

  /* Open parent relay pipe while still running as unrestricted sandwall. */
  for (int i = 0; i < 10; i++) {
    if (WaitNamedPipeW(pipeName, 1000)) break;
  }
  SECURITY_ATTRIBUTES pipeSa;
  ZeroMemory(&pipeSa, sizeof(pipeSa));
  pipeSa.nLength = sizeof(pipeSa);
  pipeSa.bInheritHandle = TRUE;
  HANDLE hPipe = CreateFileW(pipeName, GENERIC_WRITE, 0, &pipeSa,
                             OPEN_EXISTING, 0, NULL);
  if (hPipe == INVALID_HANDLE_VALUE) return 91;

  WCHAR *cmdLine = readEnvWide(L"NIMBOX_CMD");
  if (!cmdLine) {
    writePipeStr(hPipe, "sandwall-relay: missing NIMBOX_CMD\n");
    CloseHandle(hPipe);
    return 92;
  }

  HANDLE hTok = NULL;
  if (!OpenProcessToken(GetCurrentProcess(),
                        TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE |
                        TOKEN_QUERY | TOKEN_ADJUST_DEFAULT,
                        &hTok)) {
    writePipeErr(hPipe, "sandwall-relay: OpenProcessToken failed", GetLastError());
    CloseHandle(hPipe);
    return 93;
  }

  PSID userSid = getTokenUserSid(hTok);
  PSID logonSid = getTokenLogonSid(hTok);
  PSID allowSid = NULL;
  PSID everyoneSid = NULL;
  PSID restrictedSid = NULL;
  PSID systemSid = NULL;

  if (!userSid ||
      !ConvertStringSidToSidW(allowSidStr, &allowSid) ||
      !ConvertStringSidToSidW(L"S-1-1-0", &everyoneSid) ||
      !ConvertStringSidToSidW(L"S-1-5-12", &restrictedSid) ||
      !ConvertStringSidToSidW(L"S-1-5-18", &systemSid)) {
    writePipeErr(hPipe, "sandwall-relay: SID setup failed", GetLastError());
    CloseHandle(hTok);
    CloseHandle(hPipe);
    return 94;
  }

  /* Parse semicolon-separated list of slot group SIDs to disable. */
  SID_AND_ATTRIBUTES disableSids[128];
  DWORD disableCount = 0;
  if (disableListStr && disableListStr[0] != L'\0') {
    size_t len = wcslen(disableListStr);
    WCHAR *copy = (WCHAR *)HeapAlloc(GetProcessHeap(), 0, (len + 1) * sizeof(WCHAR));
    if (copy) {
      memcpy(copy, disableListStr, (len + 1) * sizeof(WCHAR));
      WCHAR *p = copy;
      while (*p && disableCount < 128) {
        WCHAR *semi = wcschr(p, L';');
        if (semi) *semi = L'\0';
        if (*p != L'\0') {
          PSID ds = NULL;
          if (ConvertStringSidToSidW(p, &ds)) {
            disableSids[disableCount].Sid = ds;
            disableSids[disableCount].Attributes = 0;
            disableCount++;
          }
        }
        if (!semi) break;
        p = semi + 1;
      }
      HeapFree(GetProcessHeap(), 0, copy);
    }
  }

  /* Also disable INTERACTIVE, BATCH, SERVICE, and Authenticated Users so
   * shared locations like C:\Users\Public (which grant INTERACTIVE/BATCH
   * rather than Users) are denied for reads as well as writes. */
  const WCHAR *extraDisable[] = { L"S-1-5-4", L"S-1-5-3", L"S-1-5-6", L"S-1-5-11" };
  for (int i = 0; i < 4 && disableCount < 128; i++) {
    PSID ds = NULL;
    if (ConvertStringSidToSidW(extraDisable[i], &ds)) {
      disableSids[disableCount].Sid = ds;
      disableSids[disableCount].Attributes = 0;
      disableCount++;
    }
  }

  /* WRITE_RESTRICTED intersection list:
   *   userSid (sandwall) - needed for MSYS2 signal pipe & user-owned objects
   *   allowSid (sandwall-k) - this session's isolated slot group
   *   everyoneSid (S-1-1-0) - needed for \Device\Null (/dev/null)
   *   restrictedSid (S-1-5-12) - kernel objects for restricted tokens
   *   logonSid - session \BaseNamedObjects
   * Authenticated Users, INTERACTIVE, and BUILTIN\Users stay excluded. */
  SID_AND_ATTRIBUTES restrictSids[5];
  DWORD restrictCount = 0;
  restrictSids[restrictCount].Sid = userSid;       restrictSids[restrictCount++].Attributes = 0;
  restrictSids[restrictCount].Sid = allowSid;      restrictSids[restrictCount++].Attributes = 0;
  restrictSids[restrictCount].Sid = everyoneSid;   restrictSids[restrictCount++].Attributes = 0;
  restrictSids[restrictCount].Sid = restrictedSid; restrictSids[restrictCount++].Attributes = 0;
  if (logonSid) {
    restrictSids[restrictCount].Sid = logonSid;    restrictSids[restrictCount++].Attributes = 0;
  }

  HANDLE hChildTok = NULL;
  if (!CreateRestrictedToken(hTok, WRITE_RESTRICTED,
                             disableCount, disableCount > 0 ? disableSids : NULL,
                             0, NULL,
                             restrictCount, restrictSids,
                             &hChildTok)) {
    writePipeErr(hPipe, "sandwall-relay: CreateRestrictedToken failed", GetLastError());
    CloseHandle(hTok);
    CloseHandle(hPipe);
    return 95;
  }

  /* Default DACL on newly created objects/files grants our slot group + user. */
  EXPLICIT_ACCESS_W eas[4];
  DWORD eaCount = 0;
  initEaSid(&eas[eaCount++], userSid);
  initEaSid(&eas[eaCount++], allowSid);
  initEaSid(&eas[eaCount++], systemSid);
  if (logonSid) initEaSid(&eas[eaCount++], logonSid);

  PACL defDacl = NULL;
  DWORD drc = SetEntriesInAclW(eaCount, eas, NULL, &defDacl);
  if (drc != ERROR_SUCCESS) {
    writePipeErr(hPipe, "sandwall-relay: SetEntriesInAclW failed", drc);
    CloseHandle(hChildTok);
    CloseHandle(hTok);
    CloseHandle(hPipe);
    return 96;
  }
  TOKEN_DEFAULT_DACL tdd;
  tdd.DefaultDacl = defDacl;
  if (!SetTokenInformation(hChildTok, TokenDefaultDacl, &tdd, sizeof(tdd))) {
    writePipeErr(hPipe, "sandwall-relay: SetTokenInformation failed", GetLastError());
    LocalFree(defDacl);
    CloseHandle(hChildTok);
    CloseHandle(hTok);
    CloseHandle(hPipe);
    return 97;
  }
  LocalFree(defDacl);

  STARTUPINFOW si;
  ZeroMemory(&si, sizeof(si));
  si.cb = sizeof(si);
  si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
  si.wShowWindow = SW_HIDE;
  si.hStdInput = NULL;
  si.hStdOutput = hPipe;
  si.hStdError = hPipe;

  PROCESS_INFORMATION pi;
  ZeroMemory(&pi, sizeof(pi));
  if (!CreateProcessAsUserW(hChildTok, NULL, cmdLine, NULL, NULL, TRUE,
                            CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) {
    writePipeErr(hPipe, "sandwall-relay: CreateProcessAsUserW failed", GetLastError());
    CloseHandle(hChildTok);
    CloseHandle(hTok);
    CloseHandle(hPipe);
    return 98;
  }

  CloseHandle(pi.hThread);
  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD exitCode = 1;
  GetExitCodeProcess(pi.hProcess, &exitCode);
  CloseHandle(pi.hProcess);
  CloseHandle(hChildTok);
  CloseHandle(hTok);
  FlushFileBuffers(hPipe);
  CloseHandle(hPipe);
  return (int)exitCode;
}
