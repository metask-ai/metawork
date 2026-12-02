// Keep fixture scripts literal through either Git Bash or a PowerShell parent.
export function windowsPowerShell(script) {
  const encoded = Buffer.from(script, "utf16le").toString("base64");
  return `powershell.exe -NoProfile -NonInteractive -EncodedCommand ${encoded}`;
}
