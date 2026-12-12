package xmwatch.android

import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Test

class StreamingNetworkTest {
    // The emulator harness supplies the expected default transport after the
    // route settles. This test never changes the device's network settings.
    @Test fun defaultRoute() {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val actual = StreamingNetwork.isCellular(context)
        val expected = InstrumentationRegistry.getArguments().getString("expectedCellular")
        if (expected != null) assertEquals(expected.toBooleanStrict(), actual)
    }
}
