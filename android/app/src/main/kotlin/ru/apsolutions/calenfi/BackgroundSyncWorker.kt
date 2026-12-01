package ru.apsolutions.calenfi

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequest
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ListenableWorker
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequest
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/// Фоновая синхронизация календарей.
///
/// Android замораживает приложение примерно через минуту после ухода с экрана
/// и режет ему сеть, поэтому таймер внутри приложения в фоне не работает:
/// встречи обновлялись, только пока Calenfi открыт. Системный планировщик
/// раз в 15 минут будит процесс, когда есть сеть. Между периодическими
/// задачами модель добавляет разовые запуски перед ожидаемыми открытиями;
/// и запускает Dart-функцию `calenfiBackgroundSync` в отдельном движке без
/// интерфейса. Она синхронизирует просроченные аккаунты, обновляет домашний
/// виджет и напоминания и сообщает «done».
open class BackgroundSyncWorker(context: Context, params: WorkerParameters) :
    ListenableWorker(context, params) {

    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var ownsRun = false

    override fun startWork(): ListenableFuture<Result> =
        CallbackToFutureAdapter.getFuture { completer ->
            main.post {
                try {
                    // Old timestamp-named jobs may still wake during upgrade.
                    if (javaClass == BackgroundSyncWorker::class.java) {
                        schedule(applicationContext)
                        completer.set(Result.success())
                        return@post
                    }
                    val slot = tags.firstOrNull { it in slots }
                    val prefs = contextPrefs(applicationContext)
                    if (slot != null && prefs.getString("pending", null) == slot) {
                        prefs.edit().remove("pending").remove("due").apply()
                    }
                    if (!running.compareAndSet(false, true)) {
                        // Already covered by the active pass, which replans on finish.
                        completer.set(Result.success())
                        return@post
                    }
                    activeSlot = slot
                    ownsRun = true
                    val loader = FlutterInjector.instance().flutterLoader()
                    loader.startInitialization(applicationContext)
                    loader.ensureInitializationComplete(applicationContext, null)
                    val created = FlutterEngine(applicationContext)
                    engine = created
                    AccountSyncChannel.attach(created)
                    MethodChannel(created.dartExecutor.binaryMessenger, CHANNEL)
                        .setMethodCallHandler { call, result ->
                            if (call.method == "schedulePredictive") {
                                schedulePredictive(applicationContext, call.argument<Number>("at")?.toLong())
                                result.success(null)
                            } else if (call.method == "done") {
                                result.success(null)
                                release()
                                completer.set(if (call.argument<Boolean>("ok") == true) Result.success() else Result.retry())
                            } else if (!AccountSyncChannel.handle(created, call, result)) {
                                result.notImplemented()
                            }
                        }
                    created.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(
                            loader.findAppBundlePath(),
                            ENTRYPOINT,
                        ),
                    )
                } catch (error: Throwable) {
                    release()
                    completer.set(Result.failure())
                }
            }
            "calenfi-background-sync"
        }

    /// Система отбирает время (лимит 10 минут) или пропала сеть.
    override fun onStopped() {
        main.post { release() }
    }

    private fun release() {
        engine?.destroy()
        engine = null
        if (ownsRun) {
            activeSlot = null
            ownsRun = false
            running.set(false)
        }
    }

    companion object {
        private val running = AtomicBoolean(false)
        private const val CHANNEL = "ru.apsolutions.calenfi/background"
        private const val ENTRYPOINT = "calenfiBackgroundSync"
        private const val WORK_NAME = "calenfi-background-sync"
        private val slots = listOf("$WORK_NAME-next-A", "$WORK_NAME-next-B")
        private var activeSlot: String? = null
        private fun contextPrefs(context: Context) =
            context.getSharedPreferences("sync-wake-v2", Context.MODE_PRIVATE)

        /// Keep only the next prediction; never replace/cancel a running job.
        /// A timestamp identity also coalesces calls from the UI and worker.
        fun schedulePredictive(context: Context, at: Long?) {
            val manager = WorkManager.getInstance(context.applicationContext)
            val prefs = contextPrefs(context)
            val pending = prefs.getString("pending", null)
            val now = System.currentTimeMillis()
            if (at == null) {
                if (pending != null && pending != activeSlot) manager.cancelUniqueWork(pending)
                prefs.edit().remove("pending").remove("due").apply()
                return
            }
            val slot = pending?.takeIf { it != activeSlot } ?: slots.first { it != activeSlot }
            // Do not postpone an earlier wake (including one delayed by Doze).
            // KEEP also repairs the slot if the process died before enqueue.
            val keep = pending == slot && prefs.getLong("due", Long.MAX_VALUE) <= at
            val due = if (keep) prefs.getLong("due", at) else at
            val request = OneTimeWorkRequest.Builder(CalendarRefreshWorker::class.java)
                .addTag(slot)
                .setInitialDelay((due - now).coerceAtLeast(0), TimeUnit.MILLISECONDS)
                .setConstraints(Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED).build())
                .build()
            manager.enqueueUniqueWork(slot, if (keep) ExistingWorkPolicy.KEEP else ExistingWorkPolicy.REPLACE, request)
            prefs.edit().putString("pending", slot).putLong("due", due).apply()
        }

        /// Ставит периодическую задачу. Вызывается при каждом запуске
        /// приложения, после обновления пакета и после перезагрузки:
        /// повторная постановка с тем же именем задачу не дублирует.
        fun schedule(context: Context) {
            val request = PeriodicWorkRequest.Builder(
                CalendarRefreshWorker::class.java,
                15,
                TimeUnit.MINUTES,
            )
                .setConstraints(
                    Constraints.Builder()
                        .setRequiredNetworkType(NetworkType.CONNECTED)
                        .build(),
                )
                .build()
            val manager = WorkManager.getInstance(context.applicationContext)
            // All 0.3.30 jobs have this implicit class tag, including lost
            // timestamp names. New work uses a distinct class and periodic name.
            manager.cancelAllWorkByTag(BackgroundSyncWorker::class.java.name)
            manager
                .enqueueUniquePeriodicWork(
                    "$WORK_NAME-periodic-v2",
                    ExistingPeriodicWorkPolicy.UPDATE,
                    request,
                )
        }
    }
}

class CalendarRefreshWorker(context: Context, params: WorkerParameters) :
    BackgroundSyncWorker(context, params)
