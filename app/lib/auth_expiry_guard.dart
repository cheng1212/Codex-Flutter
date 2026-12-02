// A-H5 令牌失效回调的代际守卫。
//
// 问题:旧登录的在途请求可能在用户重新登录之后才收到 401,回调若无
// 身份校验,会把新登录的令牌删掉、新 app dispose 掉;并发多个 401
// 还会重复 dispose。
//
// 用法:每次 _wire 新登录先 nextGeneration() 拿到代际号,回调闭包
// 捕获它;令牌失效时 tryClaim(代际号)——只有当前代际的第一次
// 调用能认领处理权,过期代际(旧登录)和并发重复调用一律拒绝。
// 登出时 invalidate() 让所有在途回调过期。

class AuthExpiryGuard {
  int _generation = 0;
  bool _claimed = false;

  /// 新登录开始:代际递增,旧登录的回调从此全部过期。
  int nextGeneration() {
    _claimed = false;
    return ++_generation;
  }

  /// 认领一次令牌失效处理:当前代际且尚未被认领才返回 true。
  bool tryClaim(int generation) {
    if (generation != _generation || _claimed) return false;
    _claimed = true;
    return true;
  }

  /// 登出/销毁:所有在途回调过期,不再处理。
  void invalidate() {
    _generation++;
    _claimed = true;
  }
}
