# ESP32 Flash

End-to-end USB serial firmware flashing integration tests for Android and Lumina.

The integration suite connects Android's USB host controller to a virtual FTDI FT232BM adapter and an Espressif ESP32-C3. The board model routes UART data and the DTR/RTS reset circuit to the Espressif emulator, preserving flash contents across reset and boot-mode transitions.

The instrumentation APK installs the signed Lumina x86_64 package environment in application-private storage, obtains a USB device descriptor through Android's USB Host API, and passes the descriptor to esptool-usbfd. The test writes a firmware image, reads it back for SHA-256 verification, and validates the transition into download mode and the boot marker of the installed firmware.

Run the **ESP32 Flash** GitHub Actions workflow to build and execute the suite. The workflow publishes emulator, UART, board event and instrumentation logs as test artifacts.
