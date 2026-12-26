import Flutter
import UIKit
import app_links

class SceneDelegate: FlutterSceneDelegate {
  // A link that starts the app arrives here only, and app_links 6 does not
  // listen for it. Links that arrive later reach the plugin by themselves.
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    if let url = connectionOptions.urlContexts.first?.url {
      AppLinks.shared.handleLink(url: url)
    }
  }
}
