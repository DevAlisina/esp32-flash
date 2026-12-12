# ESP32 Flash

End-to-end USB serial firmware flashing integration tests for Android and Lumina.

The test exercises Android USB Host, an FTDI serial adapter, the Lumina USB descriptor transport, and an emulated Espressif target. The firmware reports a boot marker over UART after flashing.

Run the **ESP32 Flash** GitHub Actions workflow to build and execute the test suite.
