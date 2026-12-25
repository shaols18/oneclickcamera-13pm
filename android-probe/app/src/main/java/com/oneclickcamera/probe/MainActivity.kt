package com.oneclickcamera.probe

import android.Manifest
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureFailure
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.RggbChannelVector
import android.hardware.camera2.params.StreamConfigurationMap
import android.graphics.ImageFormat
import android.media.ImageReader
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.provider.MediaStore
import android.util.Range
import android.util.Rational
import android.util.Size
import android.view.Gravity
import android.view.Surface
import android.view.ViewGroup
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt

class MainActivity : Activity() {

    private lateinit var statusView: TextView
    private lateinit var resultView: TextView
    private val uiHandler = Handler(Looper.getMainLooper())
    private var workerThread: HandlerThread? = null
    private var workerHandler: Handler? = null
    private var reportText = ""
    private var running = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(0xFF121418.toInt())
        }
        val bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(16, 16, 16, 12)
        }
        val btnCopy = Button(this).apply { text = "复制报告" }
        val btnSave = Button(this).apply { text = "保存 TXT" }
        val btnRerun = Button(this).apply { text = "重新探测" }
        bar.addView(btnCopy, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        bar.addView(btnSave, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        bar.addView(btnRerun, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        root.addView(bar)

        statusView = TextView(this).apply {
            text = "准备探测相机能力…"
            textSize = 13f
            setTextColor(0xFF9FD8FF.toInt())
            setPadding(16, 0, 16, 8)
        }
        root.addView(statusView)

        resultView = TextView(this).apply {
            textSize = 11f
            setTextColor(0xFFE8ECF0.toInt())
            setPadding(16, 6, 16, 24)
            setLineSpacing(2f, 1f)
        }
        root.addView(ScrollView(this).apply {
            addView(resultView, ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))

        setContentView(root)

        btnCopy.setOnClickListener {
            if (reportText.isEmpty()) {
                toast("报告还没生成")
            } else {
                val cm = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                cm.setPrimaryClip(ClipData.newPlainText("CameraProbe", reportText))
                toast("已复制，粘贴到对话发我即可")
            }
        }
        btnSave.setOnClickListener { saveReport() }
        btnRerun.setOnClickListener { startProbe() }

        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            startProbe()
        } else {
            requestPermissions(arrayOf(Manifest.permission.CAMERA), 1001)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1001) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) startProbe()
            else status("需要相机权限才能探测")
        }
    }

    override fun onDestroy() {
        super.onDestroy()
        workerThread?.quitSafely()
    }

    private fun status(text: String) {
        uiHandler.post { statusView.text = text }
    }

    private fun toast(text: String) {
        uiHandler.post { Toast.makeText(this, text, Toast.LENGTH_SHORT).show() }
    }

    private fun startProbe() {
        if (running) return
        running = true
        reportText = ""
        resultView.text = "正在探测，约 10～30 秒…"
        workerThread?.quitSafely()
        workerThread = HandlerThread("probe").apply { start() }
        workerHandler = Handler(workerThread!!.looper)
        workerHandler!!.post { doProbe() }
    }

    private fun saveReport() {
        if (reportText.isEmpty()) {
            toast("报告还没生成")
            return
        }
        try {
            val name = "CameraProbe_${Build.MODEL.replace(Regex("[^A-Za-z0-9_-]"), "_")}_${
                SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
            }.txt"
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, name)
                put(MediaStore.MediaColumns.MIME_TYPE, "text/plain")
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/CameraProbe")
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw RuntimeException("insert failed")
            val out: OutputStream = contentResolver.openOutputStream(uri) ?: throw RuntimeException("open failed")
            out.use { it.write(reportText.toByteArray(Charsets.UTF_8)) }
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            contentResolver.update(uri, values, null, null)
            toast("已保存到 下载/CameraProbe/$name")
        } catch (e: Exception) {
            toast("保存失败：${e.message}（可直接点「复制报告」）")
        }
    }

    // ------------------------------------------------------------------ 主流程

    private fun doProbe() {
        val sb = StringBuilder()
        val cm = getSystemService(Context.CAMERA_SERVICE) as CameraManager
        try {
            sb.append("=== CAMERA2 CAPABILITY PROBE v1 ===\n")
            sb.append("time: ${SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US).format(Date())}\n")
            sb.append("manufacturer: ${Build.MANUFACTURER}\n")
            sb.append("brand: ${Build.BRAND}\n")
            sb.append("model: ${Build.MODEL}\n")
            sb.append("device: ${Build.DEVICE}\n")
            sb.append("hardware: ${Build.HARDWARE}\n")
            sb.append("android: ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})\n")
            sb.append("cameras: ${cm.cameraIdList.size} -> ${cm.cameraIdList.joinToString(", ")}\n\n")

            val chars = mutableMapOf<String, CameraCharacteristics>()
            for (id in cm.cameraIdList) {
                status("读取静态能力 $id …")
                try {
                    val c = cm.getCameraCharacteristics(id)
                    chars[id] = c
                    dumpCharacteristics(sb, id, c)
                } catch (e: Exception) {
                    sb.append("### camera $id : CHARACTERISTICS ERROR ${e.javaClass.simpleName}: ${e.message}\n\n")
                }
            }

            sb.append("================ LIVE CAPTURE TESTS ================\n")
            val wideId = pickByFocal(chars, preferMid = true)
            val teleId = pickByFocal(chars, preferMid = false)
            val idsToTest = linkedSetOf<String>().apply {
                if (wideId != null) add(wideId)
                if (teleId != null) add(teleId)
                if (isEmpty()) addAll(cm.cameraIdList.take(2))
            }
            for (id in idsToTest) {
                status("实测手动曝光/白平衡 $id …")
                runManualCaptureTest(sb, cm, id, chars[id])
            }
            if (wideId != null) {
                status("实测 RAW 与深度流 $wideId …")
                runRawCaptureTest(sb, cm, wideId, chars[wideId])
                runDepthCaptureTest(sb, cm, wideId, chars[wideId])
                runPhysicalCameraTest(sb, cm, wideId, chars[wideId])
            }
            for (id in idsToTest) {
                if (id == wideId) continue
                runDepthCaptureTest(sb, cm, id, chars[id])
            }
            sb.append("================ PROBE DONE ================\n")
        } catch (e: Throwable) {
            sb.append("\nFATAL: ${e.javaClass.simpleName}: ${e.message}\n")
            e.stackTrace?.take(8)?.forEach { sb.append("  at $it\n") }
        } finally {
            reportText = sb.toString()
            uiHandler.post {
                statusView.text = "探测完成（${reportText.length} 字符）— 点「复制报告」发我"
                resultView.text = reportText
            }
            running = false
        }
    }

    private fun pickByFocal(chars: Map<String, CameraCharacteristics>, preferMid: Boolean): String? {
        val back = chars.filter { (_, c) ->
            c.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK
        }
        if (back.isEmpty()) return chars.keys.firstOrNull()
        val sorted = back.toList().sortedBy { (_, c) ->
            c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull() ?: 99f
        }
        return if (preferMid && sorted.size >= 3) sorted[sorted.size / 2].first
        else sorted.last().first
    }

    // ------------------------------------------------------------------ 静态能力

    private fun dumpCharacteristics(sb: StringBuilder, id: String, c: CameraCharacteristics) {
        sb.append("### CAMERA $id\n")
        val facing = when (c.get(CameraCharacteristics.LENS_FACING)) {
            CameraCharacteristics.LENS_FACING_BACK -> "BACK"
            CameraCharacteristics.LENS_FACING_FRONT -> "FRONT"
            else -> "EXTERNAL"
        }
        sb.append("facing: $facing\n")
        sb.append("hardwareLevel: ${hardwareLevelName(c.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL))}\n")
        sb.append("focalLengths(mm): ${fmtFloatArray(c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS))}\n")
        sb.append("apertures(f): ${fmtFloatArray(c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES))}\n")
        sb.append("sensorPhysicalSize(mm): ${c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)}\n")
        sb.append("minFocusDistance(m): ${c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE)}\n")
        sb.append("oisModes: ${fmtIntArray(c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION))}\n")
        sb.append("flashAvailable: ${c.get(CameraCharacteristics.FLASH_INFO_AVAILABLE)}\n")
        sb.append("maxDigitalZoom: ${c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM)}\n")
        if (Build.VERSION.SDK_INT >= 30) {
            sb.append("zoomRestrictions: ${c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)}\n")
        }
        sb.append("isoRange: ${fmtRange(c.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE))}\n")
        sb.append("exposureTimeRange(ns): ${fmtRange(c.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE))}\n")
        sb.append("aeCompRange: ${fmtRange(c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE))} step=${
            fmtRational(c.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP))
        }\n")
        sb.append("aeModes: ${fmtIntArray(c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_MODES))}\n")
        sb.append("awbModes: ${fmtIntArray(c.get(CameraCharacteristics.CONTROL_AWB_AVAILABLE_MODES))}\n")
        sb.append("afModes: ${fmtIntArray(c.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES))}\n")
        sb.append("colorCorrectionAberrationModes: ${
            fmtIntArray(c.get(CameraCharacteristics.COLOR_CORRECTION_AVAILABLE_ABERRATION_MODES))
        }\n")
        sb.append("maxFaceCount: ${c.get(CameraCharacteristics.STATISTICS_INFO_MAX_FACE_COUNT)}\n")
        val caps = c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
        sb.append("capabilities: ${caps?.joinToString(", ") { capabilityName(it) } ?: "null"}\n")
        sb.append("  HAS_MANUAL_SENSOR=${hasCap(caps, CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR)} " +
            "MANUAL_POST_PROCESSING=${hasCap(caps, CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_POST_PROCESSING)} " +
            "RAW=${hasCap(caps, CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_RAW)} " +
            "DEPTH_OUTPUT=${if (Build.VERSION.SDK_INT >= 28) hasCap(caps, CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_DEPTH_OUTPUT) else "n/a"} " +
            "ULTRA_HDR=${if (Build.VERSION.SDK_INT >= 30) hasCap(caps, CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_ULTRA_HIGH_RESOLUTION_SENSOR) else "n/a"}\n")
        if (Build.VERSION.SDK_INT >= 28) {
            try {
                sb.append("physicalCameraIds: ${c.physicalCameraIds.joinToString(", ")}\n")
            } catch (e: Exception) {
                sb.append("physicalCameraIds: ERROR ${e.message}\n")
            }
        }
        val map: StreamConfigurationMap? = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
        if (map != null) {
            dumpSizes(sb, "JPEG", map.getOutputSizes(ImageFormat.JPEG))
            dumpSizes(sb, "YUV_420_888", map.getOutputSizes(ImageFormat.YUV_420_888))
            dumpSizes(sb, "RAW_SENSOR", map.getOutputSizes(ImageFormat.RAW_SENSOR))
            dumpSizes(sb, "RAW10", map.getOutputSizes(ImageFormat.RAW10))
            dumpSizes(sb, "PRIVATE", map.getOutputSizes(ImageFormat.PRIVATE))
            sb.append("outputFormats: ${fmtIntArray(map.outputFormats)}\n")
        } else {
            sb.append("streamConfigMap: null\n")
        }
        if (Build.VERSION.SDK_INT >= 28) {
            try {
                val depthConfigs = c.get(CameraCharacteristics.DEPTH_AVAILABLE_DEPTH_STREAM_CONFIGURATIONS)
                sb.append("depthIsExclusive: ${c.get(CameraCharacteristics.DEPTH_DEPTH_IS_EXCLUSIVE)}\n")
                dumpSizes(sb, "DEPTH16", depthSizes(depthConfigs, ImageFormat.DEPTH16))
                dumpSizes(sb, "DEPTH_POINT_CLOUD", depthSizes(depthConfigs, ImageFormat.DEPTH_POINT_CLOUD))
                dumpSizes(sb, "DEPTH_JPEG", depthSizes(depthConfigs, ImageFormat.DEPTH_JPEG))
            } catch (e: Exception) {
                sb.append("depthConfigs: ERROR ${e.message}\n")
            }
        }
        sb.append("\n")
    }

    private fun depthSizes(
        configs: Array<android.hardware.camera2.params.StreamConfiguration>?,
        format: Int
    ): Array<Size>? {
        return configs?.filter { !it.isInput && it.format == format }?.map { it.size }?.toTypedArray()
    }

    private fun dumpSizes(sb: StringBuilder, label: String, sizes: Array<Size>?) {
        if (sizes == null || sizes.isEmpty()) {
            sb.append("  $label: none\n")
            return
        }
        val sorted = sizes.sortedByDescending { it.width.toLong() * it.height.toLong() }
        val top = sorted.take(6).joinToString(", ") { "${it.width}x${it.height}" }
        sb.append("  $label (${sizes.size}): max=$top\n")
    }

    // ------------------------------------------------------------------ 实测：手动 ISO/快门/白平衡/EV

    private fun openCamera(cm: CameraManager, id: String): CameraDevice {
        val opened = java.util.concurrent.ArrayBlockingQueue<Any>(1)
        cm.openCamera(id, object : CameraDevice.StateCallback() {
            override fun onOpened(camera: CameraDevice) { opened.offer(camera) }
            override fun onDisconnected(camera: CameraDevice) { opened.offer("disconnected"); camera.close() }
            override fun onError(camera: CameraDevice, error: Int) { opened.offer("error:$error"); camera.close() }
        }, workerHandler)
        val res = opened.poll(8, TimeUnit.SECONDS) ?: throw RuntimeException("openCamera timeout")
        if (res is CameraDevice) return res
        throw RuntimeException("openCamera failed: $res")
    }

    private fun createSession(device: CameraDevice, surfaces: List<Surface>): CameraCaptureSession {
        val q = java.util.concurrent.ArrayBlockingQueue<Any>(1)
        device.createCaptureSession(surfaces, object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(session: CameraCaptureSession) { q.offer(session) }
            override fun onConfigureFailed(session: CameraCaptureSession) { q.offer("configureFailed") }
        }, workerHandler)
        val res = q.poll(10, TimeUnit.SECONDS) ?: throw RuntimeException("createCaptureSession timeout")
        if (res is CameraCaptureSession) return res
        throw RuntimeException("createCaptureSession failed: $res")
    }

    private class Waiter {
        val latch = CountDownLatch(2)
        @Volatile var result: CaptureResult? = null
        @Volatile var failure: String? = null
    }

    private fun captureOnce(
        session: CameraCaptureSession,
        request: CaptureRequest,
        listener: ImageReader.OnImageAvailableListener,
        timeoutMs: Long = 6000
    ): CaptureResult? {
        val waiter = Waiter()
        session.capture(request, object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(s: CameraCaptureSession, r: CaptureRequest, result: TotalCaptureResult) {
                waiter.result = result
                waiter.latch.countDown()
            }
            override fun onCaptureFailed(s: CameraCaptureSession, r: CaptureRequest, f: CaptureFailure) {
                waiter.failure = "CaptureFailure reason=${f.reason}"
                waiter.latch.countDown()
                waiter.latch.countDown()
            }
        }, workerHandler)
        val ok = listener as? ImageWaiter
        ok?.waiter = waiter
        if (!waiter.latch.await(timeoutMs, TimeUnit.MILLISECONDS)) {
            waiter.failure = "capture timeout"
        }
        return waiter.result
    }

    private class ImageWaiter(var waiter: Waiter? = null) : ImageReader.OnImageAvailableListener {
        override fun onImageAvailable(reader: ImageReader) {
            try {
                val img = reader.acquireLatestImage()
                img?.close()
            } catch (_: Exception) {
            }
            waiter?.latch?.countDown()
        }
    }

    private fun pickSize(sizes: Array<Size>?, maxPixels: Long): Size? {
        if (sizes.isNullOrEmpty()) return null
        return sizes.filter { it.width.toLong() * it.height.toLong() <= maxPixels }
            .maxByOrNull { it.width.toLong() * it.height.toLong() }
            ?: sizes.minByOrNull { it.width.toLong() * it.height.toLong() }
    }

    private fun runManualCaptureTest(sb: StringBuilder, cm: CameraManager, id: String, c: CameraCharacteristics?) {
        sb.append("--- LIVE MANUAL TEST camera $id ---\n")
        var device: CameraDevice? = null
        var session: CameraCaptureSession? = null
        var reader: ImageReader? = null
        var st: SurfaceTexture? = null
        try {
            val map = c?.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            val size = pickSize(map?.getOutputSizes(ImageFormat.JPEG), 13_000_000)
                ?: throw RuntimeException("no JPEG output size")
            reader = ImageReader.newInstance(size.width, size.height, ImageFormat.JPEG, 2)
            val imgWaiter = ImageWaiter()
            reader.setOnImageAvailableListener(imgWaiter, workerHandler)
            st = SurfaceTexture(0).apply { setDefaultBufferSize(640, 480) }
            val surfaces = listOf(reader.surface, Surface(st))
            device = openCamera(cm, id)
            session = createSession(device, surfaces)

            val isoRange = c?.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)
            val expRange = c?.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)
            val wantIso = isoRange?.let { minOf(maxOf(200, it.lower), it.upper) } ?: 200
            val expNs = expRange?.let {
                val target = 10_000_000L // 1/100s
                minOf(maxOf(target, it.lower), it.upper)
            } ?: 10_000_000L

            // 1) 手动 AE + ISO + 快门 + 手动白平衡增益
            val b = device.createCaptureRequest(CameraDevice.TEMPLATE_MANUAL)
            b.addTarget(reader.surface)
            b.addTarget(Surface(st))
            b.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_OFF)
            b.set(CaptureRequest.SENSOR_SENSITIVITY, wantIso)
            b.set(CaptureRequest.SENSOR_EXPOSURE_TIME, expNs)
            b.set(CaptureRequest.CONTROL_AWB_MODE, CaptureRequest.CONTROL_AWB_MODE_OFF)
            b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_PICTURE)
            b.set(CaptureRequest.CONTROL_AWB_LOCK, true)
            val testGains = RggbChannelVector(1.0f, 0.85f, 0.85f, 1.0f)
            b.set(CaptureRequest.COLOR_CORRECTION_MODE, CaptureRequest.COLOR_CORRECTION_MODE_TRANSFORM_MATRIX)
            b.set(CaptureRequest.COLOR_CORRECTION_GAINS, testGains)
            val r1 = captureOnce(session, b.build(), imgWaiter)
            if (r1 == null) {
                sb.append("manual_iso_shutter_awb: FAIL (${imgWaiter.waiter?.failure ?: "no result"})\n")
            } else {
                val gotIso = r1.get(CaptureResult.SENSOR_SENSITIVITY)
                val gotExp = r1.get(CaptureResult.SENSOR_EXPOSURE_TIME)
                val gotAe = r1.get(CaptureResult.CONTROL_AE_MODE)
                val gotAwb = r1.get(CaptureResult.CONTROL_AWB_MODE)
                val gotGains = r1.get(CaptureResult.COLOR_CORRECTION_GAINS)
                val isoOk = gotIso == wantIso
                val expOk = gotExp != null && kotlin.math.abs(gotExp - expNs) <= maxOf(100_000L, expNs / 20)
                sb.append("manual_iso_shutter_awb: ${if (isoOk && expOk) "PASS" else "OVERRIDDEN"} " +
                    "want ISO=$wantIso exp=${expNs}ns(${fmtSec(expNs)}) -> " +
                    "got ISO=$gotIso exp=$gotExp(${gotExp?.let { fmtSec(it) }}) AE=$gotAe AWB=$gotAwb " +
                    "gains=$gotGains (want R=${testGains.red} G=${testGains.greenEven}/${testGains.greenOdd} B=${testGains.blue})\n")
            }

            // 2) 自动曝光 + EV 补偿
            val step = c?.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)
            val compRange = c?.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
            val oneEv = if (step != null && step.numerator > 0) {
                val unitsPerEv = (step.denominator.toDouble() / step.numerator.toDouble())
                (unitsPerEv * 1.0).roundToInt()
            } else 3
            val wantComp = if (compRange != null) minOf(maxOf(oneEv, compRange.lower), compRange.upper) else oneEv
            val b2 = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE)
            b2.addTarget(reader.surface)
            b2.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
            b2.set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, wantComp)
            val r2 = captureOnce(session, b2.build(), imgWaiter)
            val gotComp = r2?.get(CaptureResult.CONTROL_AE_EXPOSURE_COMPENSATION)
            sb.append("ev_compensation: ${if (r2 != null && gotComp == wantComp) "PASS" else "FAIL"} " +
                "step=${fmtRational(step)} want=$wantComp got=$gotComp\n")

            // 3) 手动对焦距离（若支持）
            val minFocus = c?.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE)
            if (minFocus != null && minFocus > 0f) {
                val b3 = device.createCaptureRequest(CameraDevice.TEMPLATE_MANUAL)
                b3.addTarget(reader.surface)
                b3.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_OFF)
                b3.set(CaptureRequest.LENS_FOCUS_DISTANCE, 0.0f)
                val r3 = captureOnce(session, b3.build(), imgWaiter)
                sb.append("manual_focus_distance: want=0.0 got=${r3?.get(CaptureResult.LENS_FOCUS_DISTANCE)} (minFocus=$minFocus)\n")
            } else {
                sb.append("manual_focus_distance: NOT_SUPPORTED (minFocus=null)\n")
            }
        } catch (e: Throwable) {
            sb.append("LIVE MANUAL TEST ERROR: ${e.javaClass.simpleName}: ${e.message}\n")
        } finally {
            session?.close()
            device?.close()
            reader?.close()
            st?.release()
            sb.append("\n")
        }
    }

    // ------------------------------------------------------------------ 实测：RAW

    private fun runRawCaptureTest(sb: StringBuilder, cm: CameraManager, id: String, c: CameraCharacteristics?) {
        sb.append("--- LIVE RAW TEST camera $id ---\n")
        var device: CameraDevice? = null
        var session: CameraCaptureSession? = null
        var reader: ImageReader? = null
        var st: SurfaceTexture? = null
        try {
            val map = c?.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            val rawSizes = map?.getOutputSizes(ImageFormat.RAW_SENSOR)
            val size = pickSize(rawSizes, 20_000_000)
                ?: throw RuntimeException("no RAW_SENSOR size")
            // 优先选小尺寸，避免 108MP RAW 一次申请数百 MB
            val chosen = rawSizes?.filter { it.width.toLong() * it.height.toLong() <= 20_000_000 }
                ?.minByOrNull { it.width.toLong() * it.height.toLong() } ?: size
            reader = ImageReader.newInstance(chosen.width, chosen.height, ImageFormat.RAW_SENSOR, 1)
            val imgWaiter = ImageWaiter()
            reader.setOnImageAvailableListener(imgWaiter, workerHandler)
            st = SurfaceTexture(0).apply { setDefaultBufferSize(640, 480) }
            device = openCamera(cm, id)
            session = createSession(device, listOf(reader.surface, Surface(st)))
            val b = device.createCaptureRequest(CameraDevice.TEMPLATE_MANUAL)
            b.addTarget(reader.surface)
            b.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_OFF)
            b.set(CaptureRequest.SENSOR_SENSITIVITY, 200)
            b.set(CaptureRequest.SENSOR_EXPOSURE_TIME, 10_000_000L)
            val img = captureOnce(session, b.build(), imgWaiter)
            sb.append("RAW_SENSOR capture: ${if (img != null) "PASS" else "FAIL (${imgWaiter.waiter?.failure})"} " +
                "size=${chosen.width}x${chosen.height} availableSizes=${rawSizes?.size ?: 0}\n")
        } catch (e: Throwable) {
            sb.append("RAW_SENSOR capture: FAIL ${e.javaClass.simpleName}: ${e.message}\n")
        } finally {
            session?.close(); device?.close(); reader?.close(); st?.release()
            sb.append("\n")
        }
    }

    // ------------------------------------------------------------------ 实测：ToF 深度流

    private fun runDepthCaptureTest(sb: StringBuilder, cm: CameraManager, id: String, c: CameraCharacteristics?) {
        sb.append("--- LIVE DEPTH TEST camera $id ---\n")
        if (Build.VERSION.SDK_INT < 28) {
            sb.append("DEPTH: API too low\n\n"); return
        }
        var device: CameraDevice? = null
        var session: CameraCaptureSession? = null
        var reader: ImageReader? = null
        var jpegReader: ImageReader? = null
        var st: SurfaceTexture? = null
        try {
            val depthConfigs = c?.get(CameraCharacteristics.DEPTH_AVAILABLE_DEPTH_STREAM_CONFIGURATIONS)
            val dSize = pickSize(depthSizes(depthConfigs, ImageFormat.DEPTH16), 2_000_000)
            if (dSize == null) {
                sb.append("DEPTH16: NOT_DECLARED\n\n"); return
            }
            val jpegMap = c?.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            val jSize = pickSize(jpegMap?.getOutputSizes(ImageFormat.JPEG), 8_000_000)
            reader = ImageReader.newInstance(dSize.width, dSize.height, ImageFormat.DEPTH16, 2)
            val imgWaiter = ImageWaiter()
            reader.setOnImageAvailableListener(imgWaiter, workerHandler)
            val surfaces = mutableListOf<Surface>(reader.surface)
            if (jSize != null) {
                jpegReader = ImageReader.newInstance(jSize.width, jSize.height, ImageFormat.JPEG, 2)
                jpegReader.setOnImageAvailableListener(ImageWaiter(), workerHandler)
                surfaces.add(jpegReader.surface)
            }
            st = SurfaceTexture(0).apply { setDefaultBufferSize(640, 480) }
            surfaces.add(Surface(st))
            device = openCamera(cm, id)
            session = createSession(device, surfaces)
            val b = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE)
            b.addTarget(reader.surface)
            jpegReader?.let { b.addTarget(it.surface) }
            val res = captureOnce(session, b.build(), imgWaiter)
            sb.append("DEPTH16 capture: ${if (res != null) "PASS" else "FAIL (${imgWaiter.waiter?.failure})"} " +
                "size=${dSize.width}x${dSize.height} exclusive=${c?.get(CameraCharacteristics.DEPTH_DEPTH_IS_EXCLUSIVE)}\n")
        } catch (e: Throwable) {
            sb.append("DEPTH16 capture: FAIL ${e.javaClass.simpleName}: ${e.message}\n")
        } finally {
            session?.close(); device?.close(); reader?.close(); jpegReader?.close(); st?.release()
            sb.append("\n")
        }
    }

    // ------------------------------------------------------------------ 实测：物理镜头直选

    private fun runPhysicalCameraTest(sb: StringBuilder, cm: CameraManager, id: String, c: CameraCharacteristics?) {
        sb.append("--- LIVE PHYSICAL CAMERA TEST $id ---\n")
        if (Build.VERSION.SDK_INT < 28) {
            sb.append("physicalCameraId: API too low\n\n"); return
        }
        val phys = try { c?.physicalCameraIds?.toList() ?: emptyList() } catch (_: Exception) { emptyList() }
        if (phys.isEmpty()) {
            sb.append("physicalCameraId: none (not logical)\n\n"); return
        }
        for (pid in phys.take(5)) {
            var device: CameraDevice? = null
            var session: CameraCaptureSession? = null
            var reader: ImageReader? = null
            try {
                val map = cm.getCameraCharacteristics(pid).get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
                val sz = pickSize(map?.getOutputSizes(ImageFormat.JPEG), 8_000_000) ?: Size(640, 480)
                reader = ImageReader.newInstance(sz.width, sz.height, ImageFormat.JPEG, 2)
                val imgWaiter = ImageWaiter()
                reader.setOnImageAvailableListener(imgWaiter, workerHandler)
                device = openCamera(cm, pid)
                session = createSession(device, listOf(reader.surface))
                val b = device.createCaptureRequest(CameraDevice.TEMPLATE_STILL_CAPTURE)
                b.addTarget(reader.surface)
                val res = captureOnce(session, b.build(), imgWaiter)
                sb.append("physicalCamera $pid direct open+capture: ${if (res != null) "PASS" else "FAIL"}\n")
            } catch (e: Throwable) {
                sb.append("physicalCamera $pid direct open+capture: FAIL ${e.javaClass.simpleName}: ${e.message}\n")
            } finally {
                session?.close(); device?.close(); reader?.close()
            }
        }
        sb.append("\n")
    }

    // ------------------------------------------------------------------ 工具

    private fun fmtSec(ns: Long): String = String.format(Locale.US, "1/%.0fs", 1e9 / maxOf(ns, 1L))
    private fun fmtRange(r: Range<*>?): String = r?.let { "${it.lower}..${it.upper}" } ?: "null"
    private fun fmtRational(r: Rational?): String = r?.let { "${it.numerator}/${it.denominator}" } ?: "null"
    private fun fmtFloatArray(a: FloatArray?): String = a?.joinToString(", ") { String.format(Locale.US, "%.3f", it) } ?: "null"
    private fun fmtIntArray(a: IntArray?): String = a?.joinToString(", ") ?: "null"
    private fun hasCap(caps: IntArray?, cap: Int): Boolean = caps?.contains(cap) == true
    private fun hardwareLevelName(v: Int?): String = when (v) {
        CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_LEGACY -> "LEGACY"
        CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_LIMITED -> "LIMITED"
        CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_FULL -> "FULL"
        CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_3 -> "LEVEL_3"
        CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL_EXTERNAL -> "EXTERNAL"
        else -> "unknown($v)"
    }
    private fun capabilityName(v: Int): String = when (v) {
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR -> "MANUAL_SENSOR"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_POST_PROCESSING -> "MANUAL_POST_PROCESSING"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_RAW -> "RAW"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_PRIVATE_REPROCESSING -> "PRIVATE_REPROCESSING"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_YUV_REPROCESSING -> "YUV_REPROCESSING"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_DEPTH_OUTPUT -> "DEPTH_OUTPUT"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA -> "LOGICAL_MULTI_CAMERA"
        CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_MONOCHROME -> "MONOCHROME"
        else -> if (Build.VERSION.SDK_INT >= 30 && v == CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES_ULTRA_HIGH_RESOLUTION_SENSOR) "ULTRA_HIGH_RESOLUTION_SENSOR"
        else "cap_$v"
    }
}
