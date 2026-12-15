package android.view;

// auto-generated android stub
public interface MenuItem {
    int getAlphabeticModifiers();
    java.lang.CharSequence getContentDescription();
    android.content.res.ColorStateList getIconTintList();
    android.graphics.PorterDuff$Mode getIconTintMode();
    int getNumericModifiers();
    java.lang.CharSequence getTooltipText();
    android.view.MenuItem setAlphabeticShortcut(char p0, int p1);
    android.view.MenuItem setContentDescription(java.lang.CharSequence p0);
    android.view.MenuItem setIconTintList(android.content.res.ColorStateList p0);
    android.view.MenuItem setIconTintMode(android.graphics.PorterDuff$Mode p0);
    android.view.MenuItem setNumericShortcut(char p0, int p1);
    android.view.MenuItem setShortcut(char p0, char p1, int p2, int p3);
    android.view.MenuItem setTooltipText(java.lang.CharSequence p0);
}
