package com.akari.speakermode;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.telephony.TelephonyManager;

public class SpeakerModeService extends Service {
    private static final String CHANNEL_ID = "akari_spk_mode";
    private static final int NOTIF_ID = 1003;
    private static final long POLL_MS = 1500L;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private AudioManager audioManager;
    private AudioDeviceCallback deviceCallback;
    private boolean receiversRegistered = false;
    private boolean lastCentered = false;
    private boolean running = false;

    private final Runnable pollRunnable = new Runnable() {
        @Override
        public void run() {
            if (!running) return;
            if (ModeHelper.getMode(SpeakerModeService.this) != ModeHelper.MODE_RIGHT_EARPIECE) {
                stopSelf();
                return;
            }
            updateBalanceIfNeeded();
            handler.postDelayed(this, POLL_MS);
        }
    };

    private final BroadcastReceiver stateReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            updateBalanceIfNeeded();
        }
    };

    @Override
    public void onCreate() {
        super.onCreate();
        audioManager = (AudioManager) getSystemService(Context.AUDIO_SERVICE);
        startForeground(NOTIF_ID, buildNotification());

        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_HEADSET_PLUG);
        filter.addAction(TelephonyManager.ACTION_PHONE_STATE_CHANGED);
        filter.addAction(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
        filter.addAction("android.bluetooth.a2dp.profile.action.CONNECTION_STATE_CHANGED");
        registerReceiver(stateReceiver, filter);
        receiversRegistered = true;

        if (audioManager != null && Build.VERSION.SDK_INT >= 23) {
            deviceCallback = new AudioDeviceCallback() {
                @Override
                public void onAudioDevicesAdded(AudioDeviceInfo[] addedDevices) {
                    updateBalanceIfNeeded();
                }

                @Override
                public void onAudioDevicesRemoved(AudioDeviceInfo[] removedDevices) {
                    updateBalanceIfNeeded();
                }
            };
            audioManager.registerAudioDeviceCallback(deviceCallback, handler);
        }

        running = true;
        lastCentered = !ModeHelper.shouldCenterBalanceForCallOrHeadset(this);
        updateBalanceIfNeeded();
        handler.postDelayed(pollRunnable, POLL_MS);
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (ModeHelper.getMode(this) != ModeHelper.MODE_RIGHT_EARPIECE || !ModeHelper.canWriteSettings(this)) {
            stopSelf();
            return START_NOT_STICKY;
        }
        updateBalanceIfNeeded();
        return START_STICKY;
    }

    private void updateBalanceIfNeeded() {
        boolean centered = ModeHelper.shouldCenterBalanceForCallOrHeadset(this);
        if (centered != lastCentered) {
            lastCentered = centered;
            ModeHelper.applyCurrentState(this);
            NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm != null) {
                nm.notify(NOTIF_ID, buildNotification());
            }
        }
    }

    private Notification buildNotification() {
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm != null && Build.VERSION.SDK_INT >= 26) {
            NotificationChannel ch = new NotificationChannel(
                    CHANNEL_ID, "Chế độ loa phải", NotificationManager.IMPORTANCE_MIN);
            ch.setShowBadge(false);
            ch.setSound(null, null);
            nm.createNotificationChannel(ch);
        }

        Intent openIntent = new Intent(this, MainActivity.class);
        int piFlags = PendingIntent.FLAG_UPDATE_CURRENT;
        PendingIntent pi = PendingIntent.getActivity(this, 0, openIntent, piFlags);

        boolean centered = ModeHelper.shouldCenterBalanceForCallOrHeadset(this);
        String text = centered
                ? "Đang tạm trả cân bằng (loa trong / tai nghe)"
                : "Media: 1 loa phải | Gọi: loa trái làm loa trong";

        Notification.Builder nb = (Build.VERSION.SDK_INT >= 26)
                ? new Notification.Builder(this, CHANNEL_ID)
                : new Notification.Builder(this);
        return nb.setSmallIcon(R.drawable.ic_speaker_tile)
                .setContentTitle("Chế độ 1 loa phải đang bật")
                .setContentText(text)
                .setContentIntent(pi)
                .setOngoing(true)
                .build();
    }

    @Override
    public void onDestroy() {
        running = false;
        handler.removeCallbacksAndMessages(null);
        if (receiversRegistered) {
            try {
                unregisterReceiver(stateReceiver);
            } catch (Exception ignored) {
            }
            receiversRegistered = false;
        }
        if (audioManager != null && deviceCallback != null && Build.VERSION.SDK_INT >= 23) {
            try {
                audioManager.unregisterAudioDeviceCallback(deviceCallback);
            } catch (Exception ignored) {
            }
        }
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
