#!/bin/bash
# Creates the Android project around index.html. Run by the GitHub workflow.
set -e
mkdir -p app/src/main/assets app/src/main/java/com/ardraw/app app/src/main/res/values
cp index.html app/src/main/assets/index.html

cat > 'settings.gradle' <<'__END_OF_FILE__'
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "ArDraw"
include ':app'
__END_OF_FILE__

cat > 'build.gradle' <<'__END_OF_FILE__'
plugins {
    id 'com.android.application' version '8.5.2' apply false
}
__END_OF_FILE__

cat > 'gradle.properties' <<'__END_OF_FILE__'
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
android.useAndroidX=true
android.nonTransitiveRClass=true
__END_OF_FILE__

cat > 'app/build.gradle' <<'__END_OF_FILE__'
plugins {
    id 'com.android.application'
}

android {
    namespace 'com.ardraw.app'
    compileSdk 34

    defaultConfig {
        applicationId 'com.ardraw.app'
        minSdk 24
        targetSdk 34
        versionCode 1
        versionName '1.0'
    }

    buildTypes {
        release {
            minifyEnabled false
            // signed with the debug key so the release APK installs without extra setup
            signingConfig signingConfigs.debug
        }
    }

    compileOptions {
        sourceCompatibility JavaVersion.VERSION_17
        targetCompatibility JavaVersion.VERSION_17
    }
}

dependencies {
    implementation 'androidx.webkit:webkit:1.11.0'
}
__END_OF_FILE__

cat > 'app/src/main/AndroidManifest.xml' <<'__END_OF_FILE__'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.CAMERA" />
    <uses-permission android:name="android.permission.WRITE_EXTERNAL_STORAGE" android:maxSdkVersion="28" />
    <uses-feature android:name="android.hardware.camera" android:required="false" />
    <uses-feature android:name="android.hardware.sensor.gyroscope" android:required="false" />

    <application
        android:label="@string/app_name"
        android:icon="@android:drawable/ic_menu_edit"
        android:hardwareAccelerated="true"
        android:supportsRtl="true"
        android:theme="@android:style/Theme.Black.NoTitleBar.Fullscreen">

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:screenOrientation="portrait"
            android:configChanges="orientation|screenSize|keyboardHidden|screenLayout|uiMode">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>
    </application>
</manifest>
__END_OF_FILE__

cat > 'app/src/main/res/values/strings.xml' <<'__END_OF_FILE__'
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string name="app_name">نقاشی AR</string>
</resources>
__END_OF_FILE__

cat > 'app/src/main/java/com/ardraw/app/MainActivity.java' <<'__END_OF_FILE__'
package com.ardraw.app;

import android.Manifest;
import android.app.Activity;
import android.content.ContentValues;
import android.content.pm.PackageManager;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.provider.MediaStore;
import android.util.Base64;
import android.view.View;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Toast;

import androidx.webkit.WebSettingsCompat;
import androidx.webkit.WebViewAssetLoader;
import androidx.webkit.WebViewFeature;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStream;
import java.util.Locale;

public class MainActivity extends Activity implements SensorEventListener {

    private static final int REQ_CAMERA = 1;
    // served from a secure https origin so the camera API is allowed
    private static final String START_URL = "https://appassets.androidplatform.net/assets/index.html";

    private WebView web;
    private PermissionRequest pendingRequest;
    private SensorManager sensorManager;
    private Sensor rotationSensor;
    // fallback for phones without a gyroscope: accelerometer (tilt) + magnetometer (compass)
    private Sensor accelSensor, magSensor;
    private final float[] grav = new float[3], geo = new float[3], rotM = new float[9];
    private boolean hasGrav = false, hasGeo = false;
    private static final float LOW_PASS = 0.15f;
    private final float[] quat = new float[4];
    private volatile String lastQuat = "";
    private volatile long sensorEvents = 0;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        web = new WebView(this);
        web.setOverScrollMode(View.OVER_SCROLL_NEVER);
        setContentView(web);

        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);

        // keep our colours as they are (no automatic dark-mode inversion)
        if (WebViewFeature.isFeatureSupported(WebViewFeature.ALGORITHMIC_DARKENING)) {
            WebSettingsCompat.setAlgorithmicDarkeningAllowed(s, false);
        }

        final WebViewAssetLoader loader = new WebViewAssetLoader.Builder()
                .addPathHandler("/assets/", new WebViewAssetLoader.AssetsPathHandler(this))
                .build();

        web.setWebViewClient(new WebViewClient() {
            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                return loader.shouldInterceptRequest(request.getUrl());
            }
        });

        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public void onPermissionRequest(final PermissionRequest request) {
                runOnUiThread(() -> {
                    if (hasCamera()) {
                        request.grant(request.getResources());
                    } else {
                        pendingRequest = request;
                        requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
                    }
                });
            }
        });

        web.addJavascriptInterface(new Bridge(), "AndroidApp");

        sensorManager = (SensorManager) getSystemService(SENSOR_SERVICE);
        if (sensorManager != null) {
            rotationSensor = sensorManager.getDefaultSensor(Sensor.TYPE_GAME_ROTATION_VECTOR);
            if (rotationSensor == null) {
                rotationSensor = sensorManager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR);
            }
            if (rotationSensor == null) {
                accelSensor = sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER);
                magSensor = sensorManager.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD);
            }
        }

        if (!hasCamera()) {
            requestPermissions(new String[]{Manifest.permission.CAMERA}, REQ_CAMERA);
        }
        web.loadUrl(START_URL);
    }

    private boolean hasCamera() {
        return checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED;
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        if (requestCode != REQ_CAMERA) return;
        boolean ok = results.length > 0 && results[0] == PackageManager.PERMISSION_GRANTED;
        if (pendingRequest != null) {
            if (ok) pendingRequest.grant(pendingRequest.getResources());
            else pendingRequest.deny();
            pendingRequest = null;
        }
        if (!ok) {
            Toast.makeText(this, "برای نقاشی روی تصویر، اجازه‌ی دوربین لازمه", Toast.LENGTH_LONG).show();
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        web.onResume();
        if (rotationSensor != null) {
            sensorManager.registerListener(this, rotationSensor, SensorManager.SENSOR_DELAY_GAME);
        } else if (accelSensor != null && magSensor != null) {
            sensorManager.registerListener(this, accelSensor, SensorManager.SENSOR_DELAY_GAME);
            sensorManager.registerListener(this, magSensor, SensorManager.SENSOR_DELAY_GAME);
        }
    }

    @Override
    protected void onPause() {
        if (sensorManager != null) sensorManager.unregisterListener(this);
        web.onPause();
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        web.destroy();
        super.onDestroy();
    }

    @Override
    public void onSensorChanged(SensorEvent event) {
        int type = event.sensor.getType();
        if (type == Sensor.TYPE_GAME_ROTATION_VECTOR || type == Sensor.TYPE_ROTATION_VECTOR) {
            // quaternion [w, x, y, z]: rotation from the phone's frame to the world frame
            SensorManager.getQuaternionFromVector(quat, event.values);
            publish();
            return;
        }
        if (type == Sensor.TYPE_ACCELEROMETER) {
            smooth(grav, event.values, hasGrav);
            hasGrav = true;
        } else if (type == Sensor.TYPE_MAGNETIC_FIELD) {
            smooth(geo, event.values, hasGeo);
            hasGeo = true;
        }
        if (hasGrav && hasGeo && SensorManager.getRotationMatrix(rotM, null, grav, geo)) {
            matrixToQuat(rotM, quat);
            publish();
        }
    }

    private static void smooth(float[] out, float[] in, boolean started) {
        for (int i = 0; i < 3; i++) out[i] = started ? out[i] + LOW_PASS * (in[i] - out[i]) : in[i];
    }

    /** Row-major 3x3 rotation matrix (device -> world) to quaternion [w, x, y, z]. */
    private static void matrixToQuat(float[] m, float[] q) {
        float tr = m[0] + m[4] + m[8];
        double S;
        if (tr > 0) {
            S = Math.sqrt(tr + 1.0) * 2;
            q[0] = (float) (0.25 * S);
            q[1] = (float) ((m[7] - m[5]) / S);
            q[2] = (float) ((m[2] - m[6]) / S);
            q[3] = (float) ((m[3] - m[1]) / S);
        } else if (m[0] > m[4] && m[0] > m[8]) {
            S = Math.sqrt(1.0 + m[0] - m[4] - m[8]) * 2;
            q[0] = (float) ((m[7] - m[5]) / S);
            q[1] = (float) (0.25 * S);
            q[2] = (float) ((m[1] + m[3]) / S);
            q[3] = (float) ((m[2] + m[6]) / S);
        } else if (m[4] > m[8]) {
            S = Math.sqrt(1.0 + m[4] - m[0] - m[8]) * 2;
            q[0] = (float) ((m[2] - m[6]) / S);
            q[1] = (float) ((m[1] + m[3]) / S);
            q[2] = (float) (0.25 * S);
            q[3] = (float) ((m[5] + m[7]) / S);
        } else {
            S = Math.sqrt(1.0 + m[8] - m[0] - m[4]) * 2;
            q[0] = (float) ((m[3] - m[1]) / S);
            q[1] = (float) ((m[2] + m[6]) / S);
            q[2] = (float) ((m[5] + m[7]) / S);
            q[3] = (float) (0.25 * S);
        }
    }

    private void publish() {
        // the page reads this every frame through AndroidApp.getQuat()
        lastQuat = String.format(Locale.US, "%.6f,%.6f,%.6f,%.6f", quat[0], quat[1], quat[2], quat[3]);
        sensorEvents++;
    }

    @Override
    public void onAccuracyChanged(Sensor sensor, int accuracy) { }

    @Override
    public void onBackPressed() {
        if (web.canGoBack()) web.goBack();
        else super.onBackPressed();
    }

    /** Called from the page: saves a snapshot to the phone's gallery. */
    private class Bridge {
        @JavascriptInterface
        public String getQuat() { return lastQuat; }

        @JavascriptInterface
        public String sensorInfo() {
            if (rotationSensor != null) return "gyro: " + rotationSensor.getName() + " / events: " + sensorEvents;
            if (accelSensor != null && magSensor != null) return "accel+compass / events: " + sensorEvents;
            return "no gyro, no compass" + (accelSensor == null ? ", no accel" : "");
        }

        @JavascriptInterface
        public void saveImage(String dataUrl) {
            String msg;
            try {
                String b64 = dataUrl.substring(dataUrl.indexOf(',') + 1);
                byte[] bytes = Base64.decode(b64, Base64.DEFAULT);
                String name = "ar-drawing-" + System.currentTimeMillis() + ".jpg";
                if (Build.VERSION.SDK_INT >= 29) {
                    ContentValues v = new ContentValues();
                    v.put(MediaStore.Images.Media.DISPLAY_NAME, name);
                    v.put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg");
                    v.put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/ArDraw");
                    Uri uri = getContentResolver().insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, v);
                    if (uri == null) throw new Exception("no uri");
                    try (OutputStream out = getContentResolver().openOutputStream(uri)) {
                        out.write(bytes);
                    }
                } else {
                    File dir = getExternalFilesDir(Environment.DIRECTORY_PICTURES);
                    File f = new File(dir, name);
                    try (FileOutputStream out = new FileOutputStream(f)) {
                        out.write(bytes);
                    }
                }
                msg = "عکس در گالری ذخیره شد ✓";
            } catch (Exception e) {
                msg = "ذخیره نشد: " + e.getMessage();
            }
            final String m = msg;
            runOnUiThread(() -> Toast.makeText(MainActivity.this, m, Toast.LENGTH_SHORT).show());
        }
    }
}
__END_OF_FILE__
echo "project ready"
