#import <TargetConditionals.h>
#if !TARGET_OS_SIMULATOR
#import "NearWhisper.h"
#include "whisper.h"

static bool nearSpeechCancelled(void *opaque) {
    return ((__bridge NearWhisper *)opaque).cancelled;
}

@implementation NearWhisper
- (NSString *)decode:(NSData *)pcm model:(NSString *)path {
    if (self.cancelled) return nil;
    const int count = (int)(pcm.length / sizeof(int16_t));
    if (count < 4000 || count > 30 * WHISPER_SAMPLE_RATE) {
        _failure = @"录音长度异常，请重新说一句";
        return nil;
    }
    NSMutableData *samples = [NSMutableData dataWithLength:(size_t)count * sizeof(float)];
    const int16_t *input = pcm.bytes;
    float *output = samples.mutableBytes;
    for (int i = 0; i < count; ++i) output[i] = input[i] / 32768.0f;

    struct whisper_context_params options = whisper_context_default_params();
    options.use_gpu = false;
    struct whisper_context *ctx = whisper_init_from_file_with_params(path.fileSystemRepresentation, options);
    if (!ctx) {
        _failure = @"离线语音模型加载失败，请检查安装包或释放内存后重试";
        return nil;
    }
    struct whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    params.language = "zh";
    params.n_threads = 3;
    params.greedy.best_of = 1;
    params.temperature_inc = 0;
    params.no_context = true;
    params.no_timestamps = true;
    params.print_progress = params.print_realtime = params.print_timestamps = params.print_special = false;
    params.abort_callback = nearSpeechCancelled;
    params.abort_callback_user_data = (__bridge void *)self;
    NSMutableString *text = [NSMutableString string];
    if (!self.cancelled && whisper_full(ctx, params, output, count) == 0) {
        int segments = whisper_full_n_segments(ctx);
        for (int i = 0; i < segments; i++) {
            const char *part = whisper_full_get_segment_text(ctx, i);
            if (part) [text appendString:[NSString stringWithUTF8String:part] ?: @""];
        }
    } else {
        _failure = @"离线语音识别中断，请重试";
    }
    whisper_free(ctx);
    return self.cancelled || _failure ? nil : text;
}
@end
#endif
