' Double-click to open the MKV subtitle extractor (no console window).
' You can also drag .mkv files or folders onto this file.
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & dir & "\MkvSubExtract.ps1"""
For Each a In WScript.Arguments
    If Right(a, 1) = "\" Then a = a & "."
    cmd = cmd & " """ & a & """"
Next
CreateObject("WScript.Shell").Run cmd, 0, False
