package xyz.block.buzz.mobile

import android.os.Build
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import androidx.annotation.RequiresApi

/**
 * Re-applies the window's current insets after each keyboard animation.
 *
 * Flutter's engine re-sends the insets it saved for the last keyboard
 * animation when the next one ends. Returning from Recents, some devices apply
 * the keyboard-hidden insets before that animation starts and none during it,
 * so the engine re-sends the earlier keyboard-shown insets and the app keeps
 * the keyboard's space with no keyboard on screen. Requesting insets after the
 * engine's re-send replaces them with the current ones.
 *
 * Remove once the Flutter stable in use includes flutter/flutter#191453.
 */
internal fun refreshInsetsAfterImeAnimations(decorView: View) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
    decorView.setWindowInsetsAnimationCallback(ImeInsetsRefreshCallback(decorView))
}

@RequiresApi(Build.VERSION_CODES.R)
private class ImeInsetsRefreshCallback(private val decorView: View) :
    WindowInsetsAnimation.Callback(DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
    override fun onProgress(
        insets: WindowInsets,
        runningAnimations: MutableList<WindowInsetsAnimation>,
    ): WindowInsets = insets

    override fun onEnd(animation: WindowInsetsAnimation) {
        if (animation.typeMask and WindowInsets.Type.ime() == 0) return
        // The request only schedules a traversal. Android runs the insets
        // animation phase before the traversal phase of the same frame, so the
        // current insets are applied after the engine's synchronous re-send
        // and before Flutter's next frame.
        decorView.requestApplyInsets()
    }
}
