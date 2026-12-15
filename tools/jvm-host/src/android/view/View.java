package android.view;

import android.content.Context;

public class View {
    public View() {}
    public View(Context c) {}
    public Context getContext() { return new Context(); }
    public void setVisibility(int v) {}
    public int getVisibility() { return 0; }
    public Object findViewById(int id) { return null; }
    public void setBackgroundColor(int color) {}
    public void post(Runnable r) { r.run(); }
    public boolean requestFocus() { return false; }
    public android.view.View getRootView() { return null; }
    public boolean isShown() { return false; }
    public void invalidate() {}
    public android.view.ViewParent getParent() { return null; }
    public android.view.ViewGroup$LayoutParams getLayoutParams() { return null; }
    public android.view.ViewTreeObserver getViewTreeObserver() { return null; }
    public android.os.IBinder getWindowToken() { return null; }
    public android.graphics.drawable.Drawable getBackground() { return null; }
    public boolean performClick() { return false; }
    public int getTop() { return 0; }
    public int getHeight() { return 0; }
    public void bringToFront() {}
    public int getPaddingLeft() { return 0; }
    public int getPaddingTop() { return 0; }
    public int getMeasuredWidth() { return 0; }
    public int getMeasuredHeight() { return 0; }
    public int getPaddingRight() { return 0; }
    public int getPaddingBottom() { return 0; }
    public int getScrollY() { return 0; }
    public boolean isAttachedToWindow() { return false; }
    public java.lang.Object getTag() { return null; }
    public int getId() { return 0; }
    public boolean isSelected() { return false; }
    public boolean isFocused() { return false; }
    public boolean isClickable() { return false; }
    public android.content.res.Resources getResources() { return null; }
    public android.view.View findViewWithTag(java.lang.Object p0) { return null; }
    public void setOnClickListener(android.view.View$OnClickListener p0) {}
    public void setTag(java.lang.Object p0) {}
    public void setPadding(int p0, int p1, int p2, int p3) {}
    public void setBackground(android.graphics.drawable.Drawable p0) {}
    public void setFocusable(boolean p0) {}
    public void setVerticalScrollBarEnabled(boolean p0) {}
    public void setMinimumHeight(int p0) {}
    public void setLayoutParams(android.view.ViewGroup$LayoutParams p0) {}
    public void setFocusableInTouchMode(boolean p0) {}
    public void setClickable(boolean p0) {}
    public void setOnKeyListener(android.view.View$OnKeyListener p0) {}
    public void setOnFocusChangeListener(android.view.View$OnFocusChangeListener p0) {}
    public void setImportantForAccessibility(int p0) {}
    public void setElevation(float p0) {}
    public void setSelected(boolean p0) {}
    public void setActivated(boolean p0) {}
    public void setBackgroundTintList(android.content.res.ColorStateList p0) {}
    public void setOnLongClickListener(android.view.View$OnLongClickListener p0) {}
    public void setOnTouchListener(android.view.View$OnTouchListener p0) {}
    public void setMinimumWidth(int p0) {}
    public void setHorizontalScrollBarEnabled(boolean p0) {}
    public void getLocationInWindow(int[] p0) {}
    public void setScaleX(float p0) {}
    public void setScaleY(float p0) {}
    public void getWindowVisibleDisplayFrame(android.graphics.Rect p0) {}
    public void getLocationOnScreen(int[] p0) {}
    public void layout(int p0, int p1, int p2, int p3) {}
    public void setMeasuredDimension(int p0, int p1) {}
    public boolean getGlobalVisibleRect(android.graphics.Rect p0) { return false; }
}
