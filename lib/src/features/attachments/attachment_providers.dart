import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/attachments/attachment_store.dart';
import '../../data/remote/supabase_provider.dart';
import '../auth/auth_providers.dart';

/// 참고 사진 저장소. 테스트는 임시 폴더 root 로 override 한다.
final attachmentStoreProvider = Provider<AttachmentStore>((ref) {
  return AttachmentStore(
    rootDir: getApplicationSupportDirectory,
    client: () => ref.read(supabaseClientProvider),
  );
});

/// 로그인 상태가 바뀔 때마다(앱 시작 포함) 밀린 업로드·원격 삭제를 처리한다.
/// app_shell 이 watch 해 살려 둔다. Supabase 미설정이면 아무 일도 없다.
final attachmentFlushProvider = Provider<void>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null) return;
  ref.read(attachmentStoreProvider).flushPending();
});

/// 사진 키 → 표시할 로컬 파일 (없으면 원격에서 받아 캐시). 못 받으면 null.
/// autoDispose — 오프라인에서 null 이 영구 캐시되지 않게 화면을 다시 열면 재시도.
final attachmentFileProvider = FutureProvider.autoDispose.family<File?, String>(
  (ref, key) => ref.watch(attachmentStoreProvider).fileFor(key),
);
