package io.github.quarkli.yorisoi;

import android.os.SystemClock;
import android.util.Log;
import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin;
import com.cloudwebrtc.webrtc.LocalTrack;
import com.cloudwebrtc.webrtc.video.LocalVideoTrack;
import com.google.mlkit.vision.common.InputImage;
import com.google.mlkit.vision.segmentation.Segmentation;
import com.google.mlkit.vision.segmentation.Segmenter;
import com.google.mlkit.vision.segmentation.selfie.SelfieSegmenterOptions;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import java.nio.ByteBuffer;
import java.util.concurrent.atomic.AtomicBoolean;
import org.webrtc.JavaI420Buffer;
import org.webrtc.VideoFrame;

final class CallBackground {
    private static final String TAG = "YorisoiCallBackground";
    private final MethodChannel channel;
    private String trackId;
    private LocalVideoTrack track;
    private BackgroundProcessor processor;

    CallBackground(BinaryMessenger messenger) {
        channel = new MethodChannel(messenger, "yorisoi/call_background");
        channel.setMethodCallHandler((call, result) -> {
            if (!call.method.equals("setBlur")) {
                result.notImplemented();
                return;
            }
            final String requestedTrack = call.argument("trackId");
            final Integer level = call.argument("level");
            if (requestedTrack == null || level == null || level < 0 || level > 3) {
                result.error("arguments", "Invalid background blur settings", null);
                return;
            }
            try {
                setBlur(requestedTrack, level);
                result.success(null);
            } catch (RuntimeException error) {
                Log.w(TAG, "Could not set background blur", error);
                result.error("background_blur", "Background blur is unavailable", null);
            }
        });
    }

    private void setBlur(String requestedTrack, int level) {
        if (level == 0) {
            if (requestedTrack.equals(trackId)) clear();
            return;
        }
        if (requestedTrack.equals(trackId)) {
            processor.level = level;
            return;
        }
        FlutterWebRTCPlugin plugin = FlutterWebRTCPlugin.sharedSingleton;
        LocalTrack local = plugin == null ? null : plugin.getLocalTrack(requestedTrack);
        if (!(local instanceof LocalVideoTrack)) {
            throw new IllegalStateException("Video track is no longer available");
        }
        clear();
        BackgroundProcessor next = new BackgroundProcessor(level);
        LocalVideoTrack videoTrack = (LocalVideoTrack) local;
        videoTrack.addProcessor(next);
        trackId = requestedTrack;
        track = videoTrack;
        processor = next;
    }

    private void clear() {
        if (track != null && processor != null) {
            track.removeProcessor(processor);
            processor.close();
        }
        trackId = null;
        track = null;
        processor = null;
    }

    void close() {
        channel.setMethodCallHandler(null);
        clear();
    }

    private static final class BackgroundProcessor
            implements LocalVideoTrack.ExternalVideoFrameProcessing {
        private final Segmenter segmenter = Segmentation.getClient(
                new SelfieSegmenterOptions.Builder()
                        .setDetectorMode(SelfieSegmenterOptions.STREAM_MODE)
                        .enableRawSizeMask()
                        .build());
        private final AtomicBoolean pending = new AtomicBoolean();
        private volatile Mask mask;
        private volatile boolean closed;
        private volatile int level;
        // These buffers belong to the WebRTC capture thread.
        private long lastSample;
        private int[] horizontal = new int[0];

        BackgroundProcessor(int level) {
            this.level = level;
        }

        @Override
        public VideoFrame onFrame(VideoFrame frame) {
            if (closed) return frame;
            final VideoFrame.Buffer source = frame.getBuffer();
            final int longest = Math.max(source.getWidth(), source.getHeight());
            final VideoFrame.Buffer scaled = longest > 640
                    ? source.cropAndScale(0, 0, source.getWidth(), source.getHeight(),
                            Math.max(2, source.getWidth() * 640 / longest) & ~1,
                            Math.max(2, source.getHeight() * 640 / longest) & ~1)
                    : null;
            final VideoFrame.I420Buffer input;
            try {
                input = (scaled == null ? source : scaled).toI420();
            } finally {
                if (scaled != null) scaled.release();
            }
            if (input == null) return frame;
            final int width = input.getWidth();
            final int height = input.getHeight();
            final int rotation = frame.getRotation();
            try {
                sampleMask(input, rotation);
                final Mask current = mask;
                final Mask foreground = current != null && current.rotation == rotation
                        && current.sourceWidth == width && current.sourceHeight == height
                        && SystemClock.elapsedRealtime() - current.sampledAt < 700 ? current : null;
                final int chromaWidth = (width + 1) / 2;
                final int chromaHeight = (height + 1) / 2;
                final int divisor = level == 1 ? 32 : level == 2 ? 20 : 12;
                final int radius = Math.max(2, Math.min(width, height) / divisor);
                final JavaI420Buffer output = JavaI420Buffer.allocate(width, height);
                try {
                    blur(input.getDataY(), input.getStrideY(), output.getDataY(), output.getStrideY(),
                            width, height, radius, foreground);
                    blur(input.getDataU(), input.getStrideU(), output.getDataU(), output.getStrideU(),
                            chromaWidth, chromaHeight, radius / 2, foreground);
                    blur(input.getDataV(), input.getStrideV(), output.getDataV(), output.getStrideV(),
                            chromaWidth, chromaHeight, radius / 2, foreground);
                    return new VideoFrame(output, rotation, frame.getTimestampNs());
                } catch (RuntimeException error) {
                    output.release();
                    throw error;
                }
            } finally {
                input.release();
            }
        }

        private void sampleMask(VideoFrame.I420Buffer input, int rotation) {
            final long now = SystemClock.elapsedRealtime();
            if (now - lastSample < 140 || !pending.compareAndSet(false, true)) return;
            lastSample = now;
            final int sourceWidth = input.getWidth();
            final int sourceHeight = input.getHeight();
            final int longest = Math.max(sourceWidth, sourceHeight);
            final int width = Math.max(2, ((sourceWidth * 192 / longest) + 1) & ~1);
            final int height = Math.max(2, ((sourceHeight * 192 / longest) + 1) & ~1);
            final byte[] nv21 = new byte[width * height * 3 / 2];
            final ByteBuffer luma = input.getDataY();
            final ByteBuffer u = input.getDataU();
            final ByteBuffer v = input.getDataV();
            for (int y = 0; y < height; y++) {
                final int sourceY = y * sourceHeight / height;
                for (int x = 0; x < width; x++) {
                    final int sourceX = x * sourceWidth / width;
                    nv21[y * width + x] = luma.get(sourceY * input.getStrideY() + sourceX);
                    if ((x & 1) == 0 && (y & 1) == 0) {
                        final int uv = width * height + (y / 2) * width + x;
                        nv21[uv] = v.get((sourceY / 2) * input.getStrideV() + sourceX / 2);
                        nv21[uv + 1] = u.get((sourceY / 2) * input.getStrideU() + sourceX / 2);
                    }
                }
            }
            try {
                segmenter.process(InputImage.fromByteArray(
                                nv21, width, height, rotation, InputImage.IMAGE_FORMAT_NV21))
                        .addOnSuccessListener(result -> {
                            if (closed) return;
                            final int maskWidth = result.getWidth();
                            final int maskHeight = result.getHeight();
                            final float[] confidence = new float[maskWidth * maskHeight];
                            final java.nio.FloatBuffer values = result.getBuffer().asFloatBuffer();
                            if (values.remaining() < confidence.length) return;
                            values.get(confidence);
                            mask = new Mask(confidence, maskWidth, maskHeight, rotation,
                                    sourceWidth, sourceHeight, now);
                        })
                        .addOnCompleteListener(task -> pending.set(false));
            } catch (RuntimeException error) {
                pending.set(false);
                Log.w(TAG, "Could not calculate the foreground mask", error);
            }
        }

        private void blur(ByteBuffer src, int srcStride, ByteBuffer dst, int dstStride,
                          int width, int height, int radius, Mask foreground) {
            final int diameter = radius * 2 + 1;
            if (horizontal.length < width * height) horizontal = new int[width * height];
            for (int y = 0; y < height; y++) {
                final int row = y * srcStride;
                int sum = 0;
                for (int k = -radius; k <= radius; k++) {
                    sum += src.get(row + clamp(k, width)) & 0xff;
                }
                for (int x = 0; x < width; x++) {
                    horizontal[y * width + x] = sum / diameter;
                    sum += (src.get(row + clamp(x + radius + 1, width)) & 0xff)
                            - (src.get(row + clamp(x - radius, width)) & 0xff);
                }
            }
            for (int x = 0; x < width; x++) {
                int sum = 0;
                for (int k = -radius; k <= radius; k++) sum += horizontal[clamp(k, height) * width + x];
                for (int y = 0; y < height; y++) {
                    final int blurred = sum / diameter;
                    final float alpha = foreground == null ? 0
                            : foreground.alpha((x + .5f) / width, (y + .5f) / height);
                    final int original = src.get(y * srcStride + x) & 0xff;
                    dst.put(y * dstStride + x, (byte) Math.round(blurred + alpha * (original - blurred)));
                    sum += horizontal[clamp(y + radius + 1, height) * width + x]
                            - horizontal[clamp(y - radius, height) * width + x];
                }
            }
        }

        void close() {
            closed = true;
            mask = null;
            segmenter.close();
        }
    }

    private static int clamp(int value, int size) {
        return Math.max(0, Math.min(value, size - 1));
    }

    private static final class Mask {
        final float[] confidence;
        final int width, height, rotation, sourceWidth, sourceHeight;
        final long sampledAt;

        Mask(float[] confidence, int width, int height, int rotation,
             int sourceWidth, int sourceHeight, long sampledAt) {
            this.confidence = confidence;
            this.width = width;
            this.height = height;
            this.rotation = rotation;
            this.sourceWidth = sourceWidth;
            this.sourceHeight = sourceHeight;
            this.sampledAt = sampledAt;
        }

        float alpha(float x, float y) {
            final float u = rotation == 90 ? 1 - y : rotation == 180 ? 1 - x : rotation == 270 ? y : x;
            final float v = rotation == 90 ? x : rotation == 180 ? 1 - y : rotation == 270 ? 1 - x : y;
            final float mx = Math.max(0, u * (width - 1));
            final float my = Math.max(0, v * (height - 1));
            final int x0 = clamp((int) mx, width);
            final int y0 = clamp((int) my, height);
            final int x1 = clamp(x0 + 1, width);
            final int y1 = clamp(y0 + 1, height);
            final float dx = mx - x0;
            final float dy = my - y0;
            final float top = confidence[y0 * width + x0] * (1 - dx) + confidence[y0 * width + x1] * dx;
            final float bottom = confidence[y1 * width + x0] * (1 - dx) + confidence[y1 * width + x1] * dx;
            final float score = top * (1 - dy) + bottom * dy;
            return Math.max(0, Math.min(1, (score - .35f) / .45f));
        }
    }
}
