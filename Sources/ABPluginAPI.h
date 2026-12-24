#import <Foundation/Foundation.h>

/// アプリ本来のバンドルID。LiveContainerのIDで動いている場合は元のIDを返す。
NSString *ABAppBundleID(void);

/// 先に読み込まれて待っているプラグインへ、本体の準備完了を知らせる。
void ABAnnouncePluginAPI(void);
