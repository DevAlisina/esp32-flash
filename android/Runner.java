package org.espflash.integration;

import android.app.Activity;
import android.app.Instrumentation;
import android.app.PendingIntent;
import android.content.*;
import android.hardware.usb.*;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.accessibility.AccessibilityNodeInfo;
import java.io.*;
import java.net.URL;
import java.nio.file.Files;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.*;
import java.util.zip.GZIPInputStream;

public final class Runner extends Instrumentation {
    private static final String RELEASE = "https://github.com/KudoPixel/lumina-packages-v2/releases/download/x86_64/";
    private static final String ACTION = "org.espflash.integration.USB_PERMISSION";
    private Bundle arguments;
    private Context context;
    private File prefix, home, temp, cache;
    private final StringBuilder log = new StringBuilder();
    static { System.loadLibrary("flashspawn"); }
    private static native int spawn(int fd, String[] args, String[] env, String log, int timeout);

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        arguments = args;
        start();
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            context = getTargetContext();
            File root = context.getFilesDir();
            prefix = directory(root, "p");
            home = directory(root, "h");
            temp = directory(root, "t");
            cache = directory(root, "cache");
            log.append("Installing Lumina bootstrap\n");
            android.util.Log.i("ESP32Flash", "Installing Lumina bootstrap");
            bootstrap();
            android.util.Log.i("ESP32Flash", "Installing Lumina packages");
            command(900, "pacman", "-Syu", "--noconfirm", "--cachedir",
                    cache.getAbsolutePath(), "esptool-usbfd", "libusbserial");
            command(30, "pacman", "-Q", "libusbserial", "esptool-usbfd");
            File image = new File(home, "firmware.bin");
            try (InputStream in = context.getAssets().open("firmware.bin");
                 OutputStream out = new FileOutputStream(image)) {
                copy(in, out);
            }
            android.util.Log.i("ESP32Flash", "Flashing ESP32");
            flash(image);
            result.putString("result", "PASS");
            finishResult(Activity.RESULT_OK, result);
        } catch (Throwable e) {
            StringWriter trace = new StringWriter();
            e.printStackTrace(new PrintWriter(trace));
            log.append(trace);
            result.putString("result", "FAIL");
            finishResult(Activity.RESULT_CANCELED, result);
        }
    }

    private void finishResult(int code, Bundle result) {
        result.putString("stream", "\n" + log.toString());
        finish(code, result);
    }

    private static File directory(File parent, String name) throws IOException {
        File file = new File(parent, name);
        if (!file.isDirectory() && !file.mkdirs()) throw new IOException("mkdir " + file);
        return file;
    }

    private static void copy(InputStream in, OutputStream out) throws IOException {
        byte[] buf = new byte[65536];
        for (int n; (n = in.read(buf)) != -1;) out.write(buf, 0, n);
    }

    private static byte[] digest(File file) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        try (InputStream in = new FileInputStream(file)) {
            byte[] buf = new byte[65536];
            for (int n; (n = in.read(buf)) != -1;) md.update(buf, 0, n);
        }
        return md.digest();
    }

    private static String hex(byte[] bytes) {
        StringBuilder result = new StringBuilder();
        for (byte b : bytes) result.append(String.format(Locale.ROOT, "%02x", b & 255));
        return result.toString();
    }

    private void bootstrap() throws Exception {
        String expected = arguments.getString("bootstrap_sha");
        if (expected == null || !expected.matches("[0-9a-f]{64}"))
            throw new IOException("Invalid bootstrap SHA-256");
        File archive = new File(cache, "lumina-bootstrap.tar.gz");
        if (!archive.isFile() || !expected.equals(hex(digest(archive)))) {
            java.net.URLConnection connection = new URL(RELEASE + archive.getName()).openConnection();
            connection.setConnectTimeout(30000);
            connection.setReadTimeout(30000);
            try (InputStream in = connection.getInputStream();
                 OutputStream out = new FileOutputStream(archive)) {
                copy(in, out);
            }
        }
        if (!expected.equals(hex(digest(archive)))) throw new IOException("Bootstrap digest mismatch");
        File tarLog = new File(temp, "tar.log");
        Process p = new ProcessBuilder("/system/bin/tar", "--no-same-owner", "-xf", "-",
                "-C", prefix.getAbsolutePath()).redirectErrorStream(true).redirectOutput(tarLog).start();
        try {
            try (InputStream in = new GZIPInputStream(new FileInputStream(archive));
                 OutputStream out = p.getOutputStream()) {
                copy(in, out);
            }
            if (!p.waitFor(120, TimeUnit.SECONDS) || p.exitValue() != 0)
                throw new IOException("Bootstrap extraction failed: " + read(tarLog));
        } finally { if (p.isAlive()) p.destroyForcibly(); }
        File conf = new File(prefix, "etc/pacman.conf");
        String config = read(conf).replace("DatabaseOptional", "DatabaseRequired");
        Files.write(conf.toPath(), config.getBytes(java.nio.charset.StandardCharsets.UTF_8));
    }

    private static String read(File file) throws IOException {
        return new String(Files.readAllBytes(file.toPath()), java.nio.charset.StandardCharsets.UTF_8);
    }

    private Map<String, String> environment() {
        Map<String, String> env = new HashMap<>(System.getenv());
        env.put("PATH", new File(prefix, "bin") + ":/system/bin");
        env.put("HOME", home.getAbsolutePath());
        env.put("TMPDIR", temp.getAbsolutePath());
        env.put("TMP", temp.getAbsolutePath());
        env.put("TEMP", temp.getAbsolutePath());
        env.put("TEMPDIR", temp.getAbsolutePath());
        File realexe = new File(context.getApplicationInfo().nativeLibraryDir, "librealexe.so");
        if (!realexe.isFile()) throw new IllegalStateException("Missing RealExe native library");
        env.put("LD_PRELOAD", realexe.getAbsolutePath());
        env.put("LUMINA_ROOT", prefix.getAbsolutePath());
        return env;
    }

    private void command(int timeout, String... args) throws Exception {
        args[0] = new File(prefix, "bin/" + args[0]).getAbsolutePath();
        List<String> argv = new ArrayList<>();
        argv.add("/system/bin/linker64");
        argv.addAll(Arrays.asList(args));
        File output = new File(temp, args[0].substring(args[0].lastIndexOf('/') + 1) + "-" + args[1].replaceAll("[^A-Za-z0-9-]", "_") + ".log");
        ProcessBuilder builder = new ProcessBuilder(argv).directory(home)
                .redirectErrorStream(true).redirectOutput(output);
        builder.environment().putAll(environment());
        Process p = builder.start();
        p.getOutputStream().close();
        try {
            if (!p.waitFor(timeout, TimeUnit.SECONDS)) throw new IOException("Command timed out");
            log.append(Arrays.toString(args)).append('\n').append(read(output)).append('\n');
            if (p.exitValue() != 0) throw new IOException("Exit " + p.exitValue());
        } finally { if (p.isAlive()) p.destroyForcibly(); }
    }

    private UsbDevice device(UsbManager manager) throws Exception {
        long deadline = SystemClock.elapsedRealtime() + 30000;
        do {
            for (UsbDevice d : manager.getDeviceList().values()) {
                if (d.getVendorId() == 0x0403 && d.getProductId() == 0x6001) return d;
            }
            SystemClock.sleep(250);
        } while (SystemClock.elapsedRealtime() < deadline);
        throw new IOException("FTDI USB device not found");
    }

    private void permission(UsbManager manager, UsbDevice device) throws Exception {
        if (manager.hasPermission(device)) return;
        CountDownLatch done = new CountDownLatch(1);
        BroadcastReceiver receiver = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) {
                if (ACTION.equals(i.getAction())) done.countDown();
            }
        };
        if (android.os.Build.VERSION.SDK_INT >= 33)
            context.registerReceiver(receiver, new IntentFilter(ACTION), Context.RECEIVER_NOT_EXPORTED);
        else context.registerReceiver(receiver, new IntentFilter(ACTION));
        PendingIntent pending = PendingIntent.getBroadcast(context, 1,
                new Intent(ACTION).setPackage(context.getPackageName()),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
        try {
            android.app.UiAutomation automation = getUiAutomation();
            android.accessibilityservice.AccessibilityServiceInfo info = automation.getServiceInfo();
            info.flags |= android.accessibilityservice.AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS;
            automation.setServiceInfo(info);
            manager.requestPermission(device, pending);
            long deadline = SystemClock.elapsedRealtime() + 30000;
            while (!done.await(250, TimeUnit.MILLISECONDS) && SystemClock.elapsedRealtime() < deadline) {
                AccessibilityNodeInfo root = automation.getRootInActiveWindow();
                if (root == null) continue;
                try {
                    if (!"com.android.systemui".contentEquals(root.getPackageName())) continue;
                    for (AccessibilityNodeInfo node : root.findAccessibilityNodeInfosByViewId("android:id/button1")) {
                        if (node.isEnabled()) node.performAction(AccessibilityNodeInfo.ACTION_CLICK);
                        node.recycle();
                    }
                } finally { root.recycle(); }
                if (manager.hasPermission(device)) break;
            }
            if (!manager.hasPermission(device)) throw new IOException("USB permission denied");
        } finally {
            pending.cancel();
            context.unregisterReceiver(receiver);
        }
    }

    private void esptool(int fd, String after, String... operation) throws Exception {
        List<String> args = new ArrayList<>(Arrays.asList(
                "/system/bin/linker64", new File(prefix, "bin/python3").getAbsolutePath(),
                "-m", "esptool_usbfd",
                "--trace", "--chip", "esp32c3", "--port", "usbfd://198", "--baud", "115200",
                "--before", "default-reset", "--after", after));
        args.addAll(Arrays.asList(operation));
        Map<String, String> processEnv = environment();
        processEnv.put("LIBUSB_DEBUG", "4");
        String[] env = processEnv.entrySet().stream()
                .map(e -> e.getKey() + "=" + e.getValue()).toArray(String[]::new);
        File output = new File(temp, "esptool-" + operation[0] + ".log");
        int rc = spawn(fd, args.toArray(new String[0]), env, output.getAbsolutePath(), 300);
        log.append(args).append('\n');
        if (output.isFile()) {
            log.append("Trace: ").append(output.getName()).append(" (")
                    .append(output.length()).append(" bytes)\n");
            try (RandomAccessFile trace = new RandomAccessFile(output, "r")) {
                int size = (int) Math.min(trace.length(), 12000);
                byte[] tail = new byte[size];
                trace.seek(trace.length() - size);
                trace.readFully(tail);
                log.append(new String(tail, java.nio.charset.StandardCharsets.UTF_8)).append('\n');
            }
        }
        if (rc != 0) throw new IOException("esptool exit " + rc);
    }

    private void flash(File image) throws Exception {
        UsbManager manager = (UsbManager) context.getSystemService(Context.USB_SERVICE);
        UsbDevice target = device(manager);
        permission(manager, target);
        UsbDeviceConnection connection = manager.openDevice(target);
        if (connection == null) throw new IOException("USB open failed");
        try {
            if (connection.getFileDescriptor() < 0) throw new IOException("USB descriptor unavailable");
            int fd = connection.getFileDescriptor();
            log.append("USB 0403:6001 opened by application\n");
            esptool(fd, "no-reset", "write-flash", "0x0", image.getAbsolutePath());
            File readback = new File(home, "readback.bin");
            esptool(fd, "hard-reset", "read-flash", "0x0", Long.toString(image.length()),
                    readback.getAbsolutePath());
            if (readback.length() != image.length() ||
                !MessageDigest.isEqual(digest(image), digest(readback)))
                throw new IOException("Flash readback differs");
            log.append("Flash readback SHA-256: ").append(hex(digest(readback))).append('\n');
        } finally {
            connection.close();
        }
    }
}
