import UIKit
import UserNotifications
import BackgroundTasks

@main
class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self

        // La tarea de fondo: iOS la despierta aunque la app esté congelada en
        // segundo plano. Tiene que registrarse antes de terminar de arrancar.
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: AlertManager.refreshTaskIdentifier,
            using: nil
        ) { task in
            AlertManager.shared.handleBackgroundRefresh(task: task)
        }

        // Recorrido antiguo de iOS: el sistema lo llama cuando puede.
        application.setMinimumBackgroundFetchInterval(UIApplication.backgroundFetchIntervalMinimum)

        let win = UIWindow(frame: UIScreen.main.bounds)
        win.rootViewController = MainViewController()
        win.makeKeyAndVisible()
        self.window = win
        return true
    }

    /// La app se va a segundo plano: se revisa la caja una vez más y se
    /// programa el refresco de fondo.
    func applicationDidEnterBackground(_ application: UIApplication) {
        AlertManager.shared.applicationDidEnterBackground()
    }

    /// La app vuelve a verse: se reinicia el reloj de avisos.
    func applicationWillEnterForeground(_ application: UIApplication) {
        AlertManager.shared.applicationWillEnterForeground()
    }

    /// Recorrido de fondo que iOS todavía usa en algunos equipos.
    func application(
        _ application: UIApplication,
        performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        AlertManager.shared.checkPending { ok in
            completionHandler(ok ? .newData : .noData)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    /// El jefe tocó el aviso: la app abre en la pantalla que corresponde.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let route = (info["lmt_route"] as? String) ?? ""
        if !route.isEmpty {
            AlertManager.shared.openRoute(route)
        }
        completionHandler()
    }
}
