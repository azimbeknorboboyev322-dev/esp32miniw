"""Android manifestga Bluetooth ruxsatlarini qo'shadi (GitHub Actions ichida ishlaydi)."""
import pathlib

manifest = pathlib.Path("android/app/src/main/AndroidManifest.xml")
text = manifest.read_text(encoding="utf-8")

perms = """
    <uses-feature android:name="android.hardware.bluetooth_le" android:required="true" />
    <uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
    <uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" />
    <uses-permission android:name="android.permission.BLUETOOTH_CONNECT" />
"""

if "BLUETOOTH_SCAN" not in text:
    text = text.replace("<application", perms + "\n    <application", 1)
    text = text.replace('android:label="esp32_logger"', 'android:label="ESP32 Logger"', 1)
    manifest.write_text(text, encoding="utf-8")
    print("Ruxsatlar qo'shildi")
else:
    print("Ruxsatlar allaqachon bor")
