package xmwatch.android

import android.net.Uri
import android.util.Base64
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.ByteArrayDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** Runs the app's playlist rewrite, key rotation, Media3 HLS and AAC decoder offline. */
@UnstableApi
class RadioEncryptedPlaybackTest {
    @Test fun renewalRejectsRenditionChangesBeforeRotatingKeys() {
        fun json(playlistRate: String, segmentRate: String, generation: Int) = JSONObject()
            .put("channelID", "test")
            .put("playlistURL", "https://cdn$generation.invalid/test_${playlistRate}_medium_v3.m3u8")
            .put("segmentBaseURL", "https://cdn$generation.invalid/HLS_test_${segmentRate}_v3/")
            .put("authorizationQuery", "?generation=$generation")
            .put("key", Base64.encodeToString(ByteArray(16) { generation.toByte() }, Base64.NO_WRAP)).toString()
        val plan = RadioStreamPlan(json("64k", "64k", 1))
        val original = plan.playlistRequest()
        for (change in listOf(json("256k", "64k", 2), json("64k", "256k", 2))) {
            assertThrows(IllegalArgumentException::class.java) { plan.renew(change) }
            assertEquals(original, plan.playlistRequest())
            assertTrue(plan.segmentURL(Uri.parse("${plan.publicRoot}/segment/sample.aac")).endsWith("?generation=1"))
        }
        plan.renew(json("64k", "64k", 3))
        assertEquals("cdn3.invalid", Uri.parse(plan.playlistRequest().first).host)
    }

    @Test fun media3DecodesSilentAacOnBothRenditionPathsAcrossKeyRenewal() {
        for (rate in listOf("64k", "256k")) decode(rate)
    }

    private fun decode(rate: String) {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val base = "https://fixture.invalid/AAC_Data/test/HLS_test_${rate}_v3/"
        val playlist = base + "test_${rate}_medium_v3.m3u8"
        fun key(n: Int) = ByteArray(16) { n.toByte() }
        fun json(n: Int) = JSONObject().put("channelID", "test").put("playlistURL", playlist)
            .put("segmentBaseURL", base).put("authorizationQuery", "?generation=$n")
            .put("key", Base64.encodeToString(key(n), Base64.NO_WRAP)).toString()
        // A silent AAC-LC stereo ADTS frame at 48 kHz from ffmpeg anullsrc.
        val frame = byteArrayOf(-1, -15, 76, -128, 1, -65, -4, 33, 16, 4, 96, -116, 28)
        val audio = ByteArray(frame.size * 96) { frame[it % frame.size] }
        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key(1), "AES"), IvParameterSpec(ByteArray(16)))
        val encrypted = cipher.doFinal(audio)
        val manifest = """#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:3
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-KEY:METHOD=AES-128,URI="key/1"
#EXTINF:2.048,
sample.aac
#EXT-X-ENDLIST
""".toByteArray()
        val plan = RadioStreamPlan(json(1))
        val requests = CopyOnWriteArrayList<String>()
        val upstream = DataSource.Factory {
            object : DataSource by ByteArrayDataSource(manifest) {
                private lateinit var delegate: ByteArrayDataSource
                override fun open(spec: DataSpec): Long {
                    val url = spec.uri.toString()
                    requests.add(url)
                    delegate = when (url) {
                        playlist -> {
                            // Renew while the old playlist is in flight. The old key
                            // must remain available, but new requests need fresh auth.
                            plan.renew(json(2))
                            ByteArrayDataSource(manifest)
                        }
                        base + "sample.aac?generation=2" -> ByteArrayDataSource(encrypted)
                        else -> throw java.io.IOException("Unexpected fixture request")
                    }
                    return delegate.open(spec)
                }
                override fun getUri(): Uri? = delegate.uri
                override fun read(buffer: ByteArray, offset: Int, length: Int) = delegate.read(buffer, offset, length)
                override fun close() { if (::delegate.isInitialized) delegate.close() }
            }
        }
        val done = CountDownLatch(1)
        val failure = AtomicReference<String>()
        lateinit var player: ExoPlayer
        instrumentation.runOnMainSync {
            player = ExoPlayer.Builder(instrumentation.targetContext).build()
            player.volume = 0f
            player.addListener(object : Player.Listener {
                override fun onPlaybackStateChanged(state: Int) {
                    if (state == Player.STATE_ENDED) done.countDown()
                }
                override fun onPlayerError(error: androidx.media3.common.PlaybackException) {
                    failure.set(error.errorCodeName)
                    done.countDown()
                }
            })
            val item = MediaItem.Builder().setUri(plan.publicPlaylist).setMimeType(MimeTypes.APPLICATION_M3U8).build()
            val source = HlsMediaSource.Factory(DataSource.Factory { RadioStreamDataSource(plan, upstream) })
            player.setMediaSource(source.createMediaSource(item))
            player.prepare()
            player.play()
        }
        try {
            assertTrue("Timed out decoding $rate", done.await(15, TimeUnit.SECONDS))
            assertNull(failure.get())
            assertEquals(listOf(playlist, base + "sample.aac?generation=2"), requests.toList())
            var format = ""
            var frames = 0
            instrumentation.runOnMainSync {
                format = RadioEngine.describeSource(player.audioFormat)
                frames = player.audioDecoderCounters?.renderedOutputBufferCount ?: 0
            }
            assertTrue("No decoded buffers for $rate", frames > 0)
            assertTrue(format, format.startsWith("AAC · 48.0 kHz"))
        } finally {
            instrumentation.runOnMainSync { player.release() }
        }
    }
}
