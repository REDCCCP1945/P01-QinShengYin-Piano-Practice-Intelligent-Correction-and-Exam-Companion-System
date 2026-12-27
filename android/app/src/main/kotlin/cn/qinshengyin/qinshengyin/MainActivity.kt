package cn.qinshengyin.qinshengyin

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null
    private var mic: MethodChannel.Result? = null
    @Volatile private var epoch = 0
    private val permission = android.Manifest.permission.RECORD_AUDIO

    private var practice = false
    private val worker = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var recorder: android.media.AudioRecord? = null

    private var speech: android.speech.tts.TextToSpeech? = null
    private var ready = false
    private var cue: String? = null

    private fun correct(text: String) {
        if (!practice) return
        if (ready) {
            speech?.speak(text, android.speech.tts.TextToSpeech.QUEUE_FLUSH, null, "pitch")
            return
        }
        cue = text
        if (speech != null) return
        speech = android.speech.tts.TextToSpeech(this) { status ->
            android.os.Handler(mainLooper).post {
                val engine = speech ?: return@post
                ready = status == android.speech.tts.TextToSpeech.SUCCESS &&
                    engine.setLanguage(java.util.Locale.SIMPLIFIED_CHINESE) >= 0
                if (ready) cue?.let { correct(it) }
                cue = null
            }
        }
    }

    private fun stopPractice(reply: MethodChannel.Result? = null) {
        cue = null
        speech?.stop()
        if (practice) epoch++
        practice = false
        worker.execute {
            recorder?.release()
            recorder = null
            reply?.success(null)
        }
    }

    override fun onDestroy() {
        speech?.shutdown()
        speech = null
        worker.shutdown()
        super.onDestroy()
    }

    private fun startPractice(reply: MethodChannel.Result) {
        val token = epoch
        worker.execute {
            val started = runCatching {
                val mono = android.media.AudioFormat.CHANNEL_IN_MONO
                val format = android.media.AudioFormat.ENCODING_PCM_16BIT
                val size = android.media.AudioRecord.getMinBufferSize(16000, mono, format)
                check(size > 0 && token == epoch)
                val device = android.media.AudioRecord(android.media.MediaRecorder.AudioSource.MIC, 16000, mono, format, maxOf(size, 32000))
                recorder = device
                device.startRecording()
                check(device.recordingState == android.media.AudioRecord.RECORDSTATE_RECORDING)
            }
            runOnUiThread {
                if (mic === reply) {
                    mic = null
                    if (started.isSuccess) reply.success(true) else {
                        stopPractice()
                        reply.error("capture", "启动失败", null)
                    }
                }
            }
        }
    }

    private fun readPractice(reply: MethodChannel.Result) {
        val token = epoch
        worker.execute {
            runCatching {
                val device = checkNotNull(recorder)
                val data = ShortArray(1600)
                var pos = 0
                val deadline = android.os.SystemClock.elapsedRealtime() + 1500
                while (pos < data.size) {
                    check(token == epoch && android.os.SystemClock.elapsedRealtime() < deadline)
                    val count = device.read(data, pos, data.size - pos, android.media.AudioRecord.READ_NON_BLOCKING)
                    check(count >= 0)
                    if (count == 0) Thread.sleep(5) else pos += count
                }
                IntArray(data.size) { data[it].toInt() }
            }.fold({ reply.success(it) }, {
                if (token != epoch) reply.success(null)
                else reply.error("capture", "读取中断", null)
            })
        }
    }

    override fun onStop() {
        epoch++
        if (practice) stopPractice()
        mic?.error("stopped", "采集中断", null)
        mic = null
        super.onStop()
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray) {
        if (code != 8014) return super.onRequestPermissionsResult(code, permissions, grants)
        val reply = mic ?: return
        if (grants.firstOrNull() == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            if (practice) startPractice(reply) else recordRoom(reply)
        } else {
            practice = false
            mic = null
            reply.success(null)
        }
    }

    private fun recordRoom(reply: MethodChannel.Result) {
        val token = epoch
        Thread {
            val data = runCatching {
                val mono = android.media.AudioFormat.CHANNEL_IN_MONO
                val format = android.media.AudioFormat.ENCODING_PCM_16BIT
                val size = android.media.AudioRecord.getMinBufferSize(16000, mono, format)
                check(size > 0 && token == epoch)
                val recorder = android.media.AudioRecord(android.media.MediaRecorder.AudioSource.MIC, 16000, mono, format, maxOf(size, 32000))
                try {
                    check(token == epoch)
                    recorder.startRecording()
                    val pcm = ShortArray(80000)
                    var pos = 0
                    val deadline = android.os.SystemClock.elapsedRealtime() + 8000
                    while (pos < pcm.size) {
                        check(token == epoch && android.os.SystemClock.elapsedRealtime() < deadline)
                        val n = recorder.read(pcm, pos, minOf(1600, pcm.size-pos), android.media.AudioRecord.READ_NON_BLOCKING)
                        check(n >= 0)
                        if (n == 0) Thread.sleep(10) else pos += n
                    }
                    IntArray(pcm.size) { pcm[it].toInt() }
                } finally { recorder.release() }
            }
            runOnUiThread {
                if (mic === reply) {
                    mic = null
                    data.fold({ reply.success(it) }, { reply.error("capture", "采集失败", null) })
                }
            }
        }.start()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: android.content.Intent?) {
        if (requestCode != 8013) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val reply = pending ?: return
        pending = null
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null) return reply.success(null)
        Thread {
            try {
                require(uri.scheme == "content")
                val text = requireNotNull(contentResolver.openInputStream(uri)).use { stream ->
                    val output = java.io.ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val n = stream.read(buffer)
                        if (n < 0) break
                        require(output.size() + n <= 4194304)
                        output.write(buffer, 0, n)
                    }
                    output.toByteArray().decodeToString(throwOnInvalidSequence = true).removePrefix("\uFEFF")
                }
                runOnUiThread { reply.success(text) }
            } catch (_: Exception) {
                runOnUiThread { reply.error("read", "请使用不超过4 MiB的UTF-8谱面", null) }
            }
        }.start()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cn.qinshengyin/storage")
            .setMethodCallHandler { call, result ->
                if (call.method == "speakCorrection") {
                    correct(call.arguments as String)
                    result.success(null)
                } else if (call.method == "stopPractice") {
                    stopPractice(result)
                } else if (call.method == "readPractice") {
                    if (practice && mic == null) readPractice(result) else result.error("stopped", "采集已停止", null)
                } else if (call.method == "captureRoom" || call.method == "startPractice") {
                    if (mic != null || practice) return@setMethodCallHandler result.error("busy", "正在采集", null)
                    practice = call.method == "startPractice"
                    mic = result
                    if (checkSelfPermission(permission) == android.content.pm.PackageManager.PERMISSION_GRANTED) {
                        if (practice) startPractice(result) else recordRoom(result)
                    } else requestPermissions(arrayOf(permission), 8014)
                } else if (call.method == "getApplicationFilesPath") {
                    result.success(filesDir.absolutePath)
                } else if (call.method == "pickMusicXml") {
                    if (pending != null) return@setMethodCallHandler result.error("busy", "正在选择文件", null)
                    pending = result
                    try {
                        startActivityForResult(android.content.Intent(android.content.Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(android.content.Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                        }, 8013)
                    } catch (_: android.content.ActivityNotFoundException) {
                        pending = null
                        result.error("picker", "没有可用的文件选择器", null)
                    }
                } else {
                    result.notImplemented()
                }
            }
    }
}
