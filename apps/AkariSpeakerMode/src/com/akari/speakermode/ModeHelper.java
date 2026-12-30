package com.akari.speakermode;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.os.Build;
import android.provider.Settings;

public final class ModeHelper {
    public static final int MODE_STEREO = 0;
    public static final int MODE_MONO = 1;
    public static final int MODE_RIGHT_EARPIECE = 2;

    private static final String PREFS = "akari_speaker_mode";
    private static final String KEY_MODE = "mode";
    private static final String KEY_MASTER_MONO = "master_mono";
    private static final String KEY_MASTER_BALANCE = "master_balance";

    private ModeHelper() {}

    public static int getMode(Context ctx) {
        SharedPreferences sp = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
        int m = sp.getInt(KEY_MODE, MODE_STEREO);
        if (m < MODE_STEREO || m > MODE_RIGHT_EARPIECE) {
            return MODE_STEREO;
        }
        return m;
    }

    public static String getModeLabel(int mode) {
        switch (mode) {
            case MODE_MONO:
                return "Loa: Mono";
            case MODE_RIGHT_EARPIECE:
                return "Loa: Phải+LT";
            case MODE_STEREO:
            default:
                return "Loa: Stereo";
        }
    }

    public static String getModeDescription(int mode) {
        switch (mode) {
            case MODE_MONO:
                return "Mono: Gộp trái + phải phát đều ra cả 2 loa";
            case MODE_RIGHT_EARPIECE:
                return "1 loa phải: Media chỉ ra loa phải (gộp L+R). Khi gọi điện, loa trái tự mở làm loa trong.";
            case MODE_STEREO:
            default:
                return "Stereo: 2 loa trái / phải riêng biệt (mặc định)";
        }
    }

    public static boolean canWriteSettings(Context ctx) {
        return ctx.checkSelfPermission("android.permission.WRITE_SECURE_SETTINGS")
                == android.content.pm.PackageManager.PERMISSION_GRANTED;
    }

    public static void setMode(Context ctx, int mode) {
        if (mode < MODE_STEREO || mode > MODE_RIGHT_EARPIECE) {
            mode = MODE_STEREO;
        }
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .edit()
                .putInt(KEY_MODE, mode)
                .apply();

        applyCurrentState(ctx);
        syncService(ctx, mode);
    }

    public static int cycleMode(Context ctx) {
        int next = (getMode(ctx) + 1) % 3;
        setMode(ctx, next);
        return next;
    }

    public static void syncService(Context ctx, int mode) {
        Intent svc = new Intent(ctx, SpeakerModeService.class);
        if (mode == MODE_RIGHT_EARPIECE && canWriteSettings(ctx)) {
            if (Build.VERSION.SDK_INT >= 26) {
                ctx.startForegroundService(svc);
            } else {
                ctx.startService(svc);
            }
        } else {
            ctx.stopService(svc);
        }
    }

    public static boolean shouldCenterBalanceForCallOrHeadset(Context ctx) {
        AudioManager am = (AudioManager) ctx.getSystemService(Context.AUDIO_SERVICE);
        if (am == null) return false;

        int audioMode = am.getMode();
        if (audioMode == AudioManager.MODE_IN_CALL
                || audioMode == AudioManager.MODE_IN_COMMUNICATION
                || audioMode == AudioManager.MODE_RINGTONE) {
            return true;
        }

        if (Build.VERSION.SDK_INT >= 23) {
            AudioDeviceInfo[] outs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS);
            for (AudioDeviceInfo d : outs) {
                int t = d.getType();
                if (t == AudioDeviceInfo.TYPE_WIRED_HEADSET
                        || t == AudioDeviceInfo.TYPE_WIRED_HEADPHONES
                        || t == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP
                        || t == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                        || t == AudioDeviceInfo.TYPE_USB_HEADSET
                        || t == AudioDeviceInfo.TYPE_USB_DEVICE
                        || t == AudioDeviceInfo.TYPE_LINE_ANALOG
                        || t == AudioDeviceInfo.TYPE_LINE_DIGITAL) {
                    return true;
                }
            }
        }
        return false;
    }

    public static void applyCurrentState(Context ctx) {
        if (!canWriteSettings(ctx)) return;
        int mode = getMode(ctx);
        try {
            if (mode == MODE_STEREO) {
                Settings.System.putInt(ctx.getContentResolver(), KEY_MASTER_MONO, 0);
                Settings.System.putFloat(ctx.getContentResolver(), KEY_MASTER_BALANCE, 0.0f);
            } else if (mode == MODE_MONO) {
                Settings.System.putInt(ctx.getContentResolver(), KEY_MASTER_MONO, 1);
                Settings.System.putFloat(ctx.getContentResolver(), KEY_MASTER_BALANCE, 0.0f);
            } else {
                // Mode 3: Right speaker for media (mono downmix so left audio isn't lost),
                // but automatically restore centered balance for calls (earpiece = SpkrLeft)
                // and wired/USB/Bluetooth headsets.
                boolean center = shouldCenterBalanceForCallOrHeadset(ctx);
                Settings.System.putInt(ctx.getContentResolver(), KEY_MASTER_MONO, 1);
                Settings.System.putFloat(ctx.getContentResolver(), KEY_MASTER_BALANCE, center ? 0.0f : 1.0f);
            }
        } catch (RuntimeException ignored) {
        }
    }
}
