Option Explicit

' Windowless command launcher for Windows Task Scheduler (T107, issue #221).
' Invoked as:
'   wscript.exe //B //NoLogo "<path>\task-hidden-launcher.vbs" <command> [args...]
'
' - Reconstructs the child command line from WScript.Arguments.
' - Runs it hidden (window style 0), waiting for completion (bWaitOnReturn=True).
' - Propagates the child exit code via WScript.Quit so Task Scheduler
'   LastTaskResult reflects the real result.
' - Exits with code 2 when called with no arguments.
' - Never shows a window or message box. Use //B //NoLogo in the task action
'   to suppress script-engine error UI.
'
' Quoting: any argument that is empty or contains whitespace or a double quote
' is wrapped in double quotes. Inner double quotes are escaped as \" and
' backslashes immediately preceding a quote are doubled, matching the
' Microsoft C/C++ command-line parsing convention.

Dim i, arg, cmd, rc, sh

Function QuoteArg(s)
  Dim needsQuote, j, ch, backslashes, out
  needsQuote = False
  If Len(s) = 0 Then
    needsQuote = True
  Else
    For j = 1 To Len(s)
      ch = Mid(s, j, 1)
      If ch = " " Or ch = vbTab Or ch = """" Then
        needsQuote = True
        Exit For
      End If
    Next
  End If

  If Not needsQuote Then
    QuoteArg = s
    Exit Function
  End If

  out = """"
  j = 1
  Do While j <= Len(s)
    backslashes = 0
    Do While j <= Len(s) And Mid(s, j, 1) = "\"
      backslashes = backslashes + 1
      j = j + 1
    Loop
    If j > Len(s) Then
      out = out & String(backslashes * 2, "\")
      Exit Do
    ElseIf Mid(s, j, 1) = """" Then
      out = out & String(backslashes * 2 + 1, "\") & """"
    Else
      out = out & String(backslashes, "\") & Mid(s, j, 1)
    End If
    j = j + 1
  Loop
  out = out & """"
  QuoteArg = out
End Function

If WScript.Arguments.Count = 0 Then
  WScript.Quit 2
End If

cmd = ""
For i = 0 To WScript.Arguments.Count - 1
  arg = WScript.Arguments(i)
  If i > 0 Then cmd = cmd & " "
  cmd = cmd & QuoteArg(arg)
Next

On Error Resume Next
Set sh = CreateObject("WScript.Shell")
If Err.Number <> 0 Then
  WScript.Quit 2
End If
rc = sh.Run(cmd, 0, True)
If Err.Number <> 0 Then
  WScript.Quit 2
End If
WScript.Quit rc
