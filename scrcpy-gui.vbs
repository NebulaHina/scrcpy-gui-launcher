Option Explicit
Dim sh, fso, base, ps, psExe, winDir, i, args, cmd, msgNotFound, msgTitle

Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

base = fso.GetParentFolderName(WScript.ScriptFullName)
ps = base & "\scrcpy-gui.ps1"

msgNotFound = ChrW(25214) & ChrW(19981) & ChrW(21040) & ChrW(20027) & ChrW(31243) & ChrW(24335) & ChrW(33139) & ChrW(26412) & ChrW(65306)
msgTitle = ChrW(25163) & ChrW(27231) & ChrW(37857) & ChrW(20687) & " " & ChrW(8212) & " scrcpy " & ChrW(21855) & ChrW(21205) & ChrW(22120)

If Not fso.FileExists(ps) Then
    MsgBox msgNotFound & vbCrLf & ps, vbCritical, msgTitle
    WScript.Quit 1
End If

sh.CurrentDirectory = base

winDir = sh.ExpandEnvironmentStrings("%SystemRoot%")
psExe = winDir & "\System32\WindowsPowerShell\v1.0\powershell.exe"
If Not fso.FileExists(psExe) Then psExe = "powershell.exe"

args = ""
For i = 0 To WScript.Arguments.Count - 1
    args = args & " """ & Replace(WScript.Arguments(i), """", """""") & """"
Next

cmd = """" & psExe & """ -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & ps & """" & args
sh.Run cmd, 0, False
