package android.app;

import android.content.Context;

public class Activity extends Context {
    public void runOnUiThread(Runnable r) { r.run(); }
    public android.view.Window getWindow() { return new android.view.Window(); }
    public void onCreate(android.os.Bundle b) {}
    public void setContentView(int id) {}
    public boolean isFinishing() { return false; }
    public android.content.ComponentName getComponentName() { return null; }
    public void finish() {}
    public boolean isDestroyed() { return false; }
    public int checkSelfPermission(java.lang.String p0) { return 0; }
    public void requestPermissions(java.lang.String[] p0, int p1) {}
    public android.view.View findViewById(int p0) { return null; }
}
