package io.openlistdrive.shared

/**
 * Platform-native secure credential boundary (`expect/actual`).
 * Each platform binds to OS-backed secure storage (Apple Keychain, Windows DPAPI/CredMan, Android Keystore).
 */
expect class PlatformCredentialBackend() {
    val backendName: String
}
