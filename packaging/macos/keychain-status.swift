import Foundation
import Security

guard CommandLine.arguments.count == 2 else {
    fputs("usage: keychain-status.swift <keychain-path>\n", stderr)
    exit(64)
}

func check(_ status: OSStatus, _ operation: String) {
    guard status == errSecSuccess else {
        fputs("\(operation) failed (OSStatus \(status))\n", stderr)
        exit(1)
    }
}

// Reading the status bits does not prompt to unlock the keychain.
var keychain: SecKeychain?
check(SecKeychainOpen(CommandLine.arguments[1], &keychain), "SecKeychainOpen")
var status: SecKeychainStatus = 0
check(SecKeychainGetStatus(keychain, &status), "SecKeychainGetStatus")
print(status & kSecUnlockStateStatus != 0 ? "unlocked" : "locked")
