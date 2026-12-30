package com.akari.speakermode;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Bundle;
import android.provider.Settings;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

public class MainActivity extends Activity {
    private TextView statusView;
    private TextView permView;
    private Button permBtn;
    private Button btnStereo;
    private Button btnMono;
    private Button btnRight;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.parseColor("#111318"));
        int pad = dp(20);
        root.setPadding(pad, dp(42), pad, pad);

        TextView title = new TextView(this);
        title.setText("Chế độ loa Xperia XZ2");
        title.setTextColor(Color.WHITE);
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 22);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        root.addView(title);

        statusView = new TextView(this);
        statusView.setTextColor(Color.parseColor("#B8C0CC"));
        statusView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        LinearLayout.LayoutParams statusLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        statusLp.topMargin = dp(8);
        statusLp.bottomMargin = dp(20);
        root.addView(statusView, statusLp);

        permView = new TextView(this);
        permView.setText("Cần cấp quyền WRITE_SECURE_SETTINGS 1 lần qua ADB:\nadb shell pm grant com.akari.speakermode android.permission.WRITE_SECURE_SETTINGS");
        permView.setTextColor(Color.parseColor("#FFB74D"));
        permView.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        root.addView(permView);

        permBtn = makeButton("Kiểm tra lại quyền", "#E65100");
        permBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                refreshUi();
                if (!ModeHelper.canWriteSettings(MainActivity.this)) {
                    Toast.makeText(MainActivity.this, "Chưa có WRITE_SECURE_SETTINGS", Toast.LENGTH_SHORT).show();
                }
            }
        });
        LinearLayout.LayoutParams permBtnLp = btnParams();
        permBtnLp.bottomMargin = dp(18);
        root.addView(permBtn, permBtnLp);

        btnStereo = makeButton("1. Stereo  (2 loa trái / phải)", "#252B36");
        btnStereo.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                chooseMode(ModeHelper.MODE_STEREO);
            }
        });
        root.addView(btnStereo, btnParams());

        btnMono = makeButton("2. Mono  (gộp L+R cả 2 loa)", "#252B36");
        btnMono.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                chooseMode(ModeHelper.MODE_MONO);
            }
        });
        root.addView(btnMono, btnParams());

        btnRight = makeButton("3. 1 loa phải  (loa trái làm loa trong)", "#252B36");
        btnRight.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                chooseMode(ModeHelper.MODE_RIGHT_EARPIECE);
            }
        });
        root.addView(btnRight, btnParams());

        TextView note = new TextView(this);
        note.setText("Mẹo: Thêm ô 'Chế độ loa' vào bảng Cài đặt nhanh (Quick Settings) để bấm xoay vòng 3 chế độ.\n\n"
                + "• Chế độ 1 & 2: không chạy ngầm (0 MB RAM).\n"
                + "• Chế độ 3: media gộp L+R ra loa phải (SpkrRight); khi có cuộc gọi hoặc cắm tai nghe/BT sẽ tự trả cân bằng để loa trái (SpkrLeft) làm loa trong bình thường.");
        note.setTextColor(Color.parseColor("#8A94A6"));
        note.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        LinearLayout.LayoutParams noteLp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        noteLp.topMargin = dp(20);
        root.addView(note, noteLp);

        setContentView(root);
    }

    @Override
    protected void onResume() {
        super.onResume();
        refreshUi();
    }

    private void chooseMode(int mode) {
        if (!ModeHelper.canWriteSettings(this)) {
            Toast.makeText(this, "Chưa cấp WRITE_SECURE_SETTINGS (chạy lệnh ADB 1 lần)", Toast.LENGTH_SHORT).show();
            return;
        }
        ModeHelper.setMode(this, mode);
        Toast.makeText(this, "Đã bật: " + ModeHelper.getModeLabel(mode), Toast.LENGTH_SHORT).show();
        refreshUi();
    }

    private void refreshUi() {
        boolean canWrite = ModeHelper.canWriteSettings(this);
        permView.setVisibility(canWrite ? View.GONE : View.VISIBLE);
        permBtn.setVisibility(canWrite ? View.GONE : View.VISIBLE);

        int mode = ModeHelper.getMode(this);
        statusView.setText(ModeHelper.getModeDescription(mode));
        setButtonActive(btnStereo, mode == ModeHelper.MODE_STEREO);
        setButtonActive(btnMono, mode == ModeHelper.MODE_MONO);
        setButtonActive(btnRight, mode == ModeHelper.MODE_RIGHT_EARPIECE);
    }

    private void setButtonActive(Button btn, boolean active) {
        GradientDrawable gd = new GradientDrawable();
        gd.setCornerRadius(dp(12));
        gd.setColor(Color.parseColor(active ? "#1E88E5" : "#252B36"));
        if (active) {
            gd.setStroke(dp(1), Color.parseColor("#64B5F6"));
        }
        btn.setBackground(gd);
    }

    private Button makeButton(String text, String colorHex) {
        Button b = new Button(this);
        b.setAllCaps(false);
        b.setText(text);
        b.setTextColor(Color.WHITE);
        b.setTextSize(TypedValue.COMPLEX_UNIT_SP, 15);
        b.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        b.setPadding(dp(18), dp(14), dp(18), dp(14));
        GradientDrawable gd = new GradientDrawable();
        gd.setCornerRadius(dp(12));
        gd.setColor(Color.parseColor(colorHex));
        b.setBackground(gd);
        return b;
    }

    private LinearLayout.LayoutParams btnParams() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        lp.topMargin = dp(10);
        return lp;
    }

    private int dp(int v) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, v, getResources().getDisplayMetrics()));
    }
}
