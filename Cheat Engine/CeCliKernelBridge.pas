unit CeCliKernelBridge;
{ CTF-HD2-MEMLAB-01 内核桥接版 CE CLI（新分支 ce-cli-kernel；r3 原版不受影响）

  作用：CLI 启动时把自己进程的进程内存 API（OpenProcess / ReadProcessMemory /
  WriteProcessMemory / VirtualQueryEx / VirtualProtectEx / VirtualAllocEx /
  VirtualFreeEx）改道到靶场配对驱动（driver_sdk 的 driver_memory），
  并拦截 CE 自有 dbk*.sys 内核驱动的安装。

  为什么：r3 版直接用 PROCESS_VM_* 句柄读写靶标，靶标反作弊会判定并结束游戏；
  驱动版不打开任何 VM 句柄，靶标侧看不到内存访问来源。

  找不到桥接 DLL 或未提权时自动退回 r3 行为，不改变原版语义。
  桥接日志：%TEMP%\ce-driver-bridge.log
  本单元日志：%TEMP%\ce-kernel-bridge-unit.log }

{$mode objfpc}{$H+}

interface

function KernelBridgeAvailable: Boolean;
function KernelBridgeDllPath: string;
procedure EnsureKernelBridge;

implementation

uses
  SysUtils, Classes, Windows;

const
  kernel32 = 'kernel32.dll';

// 直接声明 W 版本，避免 RTL 的 ANSI/Unicode 映射歧义（这里只做窄用途）。
function ApiGetModuleFileNameW(hModule: HMODULE; lpFilename: PWideChar; nSize: DWORD): DWORD;
  stdcall; external kernel32 name 'GetModuleFileNameW';
function ApiGetEnvironmentVariableW(lpName: PWideChar; lpBuffer: PWideChar; nSize: DWORD): DWORD;
  stdcall; external kernel32 name 'GetEnvironmentVariableW';
function ApiLoadLibraryW(lpLibFileName: PWideChar): HMODULE;
  stdcall; external kernel32 name 'LoadLibraryW';

var
  BridgeModule: HMODULE = 0;
  BridgePath: string = '';

procedure UnitLog(const Text: string);
var
  Names: array[0..1] of string;
  Buffer: array[0..MAX_PATH - 1] of WideChar;
  I: Integer;
  Stream: TFileStream;
  Line: UTF8String;
begin
  if ApiGetEnvironmentVariableW('TEMP', @Buffer[0], DWORD(Length(Buffer))) > 0 then
    Names[0] := string(Buffer) + '\ce-kernel-bridge-unit.log'
  else
    Names[0] := 'C:\Windows\Temp\ce-kernel-bridge-unit.log';
  Names[1] := 'D:\Projects\LiqiuGameMod\ce-cli-kernel\unit.log';
  Line := UTF8String(Text + LineEnding);
  for I := Low(Names) to High(Names) do
  begin
    try
      Stream := TFileStream.Create(Names[I], fmCreate);
      try
        Stream.WriteBuffer(Line[1], Length(Line));
      finally
        Stream.Free;
      end;
    except
      // 日志失败不影响 CLI
    end;
  end;
end;

function CandidatePaths: TStringList;
var
  ExePath, ExeDir: string;
  Buffer: array[0..MAX_PATH - 1] of WideChar;
begin
  Result := TStringList.Create;
  if ApiGetEnvironmentVariableW('CE_BRIDGE_DLL', @Buffer[0], DWORD(Length(Buffer))) > 0 then
    Result.Add(string(Buffer));
  ExePath := '';
  if ApiGetModuleFileNameW(0, @Buffer[0], DWORD(Length(Buffer))) > 0 then
    ExePath := string(Buffer);
  ExeDir := ExtractFileDir(ExePath);
  if ExeDir <> '' then
  begin
    Result.Add(IncludeTrailingPathDelimiter(ExeDir) + 'ce-driver-bridge.dll');
    Result.Add(IncludeTrailingPathDelimiter(ExeDir) + '..' + PathDelim + 'ce-driver-bridge.dll');
    Result.Add(IncludeTrailingPathDelimiter(ExeDir) + '..' + PathDelim + '..' + PathDelim +
      'ce-driver-bridge' + PathDelim + 'bin' + PathDelim + 'ce-driver-bridge.dll');
  end;
end;

procedure EnableBridgePrivilege(const Name: PChar);
var
  Token: THandle;
  Tp, Prev: TOKEN_PRIVILEGES;
  RetLen: DWORD;
begin
  Token := 0;
  if not OpenProcessToken(GetCurrentProcess, TOKEN_QUERY or TOKEN_ADJUST_PRIVILEGES, Token) then
    Exit;
  try
    ZeroMemory(@Tp, SizeOf(Tp));
    ZeroMemory(@Prev, SizeOf(Prev));
    RetLen := 0;
    if LookupPrivilegeValue(nil, Name, Tp.Privileges[0].Luid) then
    begin
      Tp.PrivilegeCount := 1;
      Tp.Privileges[0].Attributes := SE_PRIVILEGE_ENABLED;
      AdjustTokenPrivileges(Token, False, Tp, SizeOf(Tp), Prev, RetLen);
    end;
  finally
    CloseHandle(Token);
  end;
end;

procedure AttachBridge;
var
  Candidates: TStringList;
  I: Integer;
  Tried: string;
begin
  EnableBridgePrivilege('SeDebugPrivilege');
  EnableBridgePrivilege('SeLoadDriverPrivilege');
  WriteLn(ErrOutput, 'CEBRIDGE attach start');
  Candidates := CandidatePaths;
  Tried := '';
  try
    for I := 0 to Candidates.Count - 1 do
    begin
      Tried := Tried + Candidates[I] + LineEnding;
      if not FileExists(Candidates[I]) then
        Continue;
      BridgePath := Candidates[I];
      BridgeModule := ApiLoadLibraryW(PWideChar(WideString(BridgePath)));
      if BridgeModule <> 0 then
      begin
        WriteLn(ErrOutput, 'CEBRIDGE loaded ' + BridgePath);
        UnitLog('loaded ' + BridgePath);
        Exit;
      end;
      UnitLog('LoadLibrary failed ' + IntToStr(GetLastError) + ' ' + BridgePath);
    end;
    UnitLog('bridge dll not found; tried:' + LineEnding + Tried);
  finally
    Candidates.Free;
  end;
end;

function KernelBridgeAvailable: Boolean;
begin
  Result := BridgeModule <> 0;
end;

function KernelBridgeDllPath: string;
begin
  Result := BridgePath;
end;

procedure EnsureKernelBridge;
begin
  if BridgeModule = 0 then
    AttachBridge;
end;

initialization
  AttachBridge;

finalization
  if BridgeModule <> 0 then
  begin
    FreeLibrary(BridgeModule);
    BridgeModule := 0;
  end;

end.
