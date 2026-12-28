#import "NearLocalServices.h"
#import <arpa/inet.h>
#import <dispatch/dispatch.h>
#import <dns_sd.h>

// 所有操作、回调及销毁都在主队列上。只取本机注册的 SRV 端口，永不拨打解析出的主机。
@implementation NearLocalServices {
    DNSServiceRef _service;
    DNSServiceRef _check;
    NSString *_offerName;
    DNSServiceRef _resolver;
    NSMutableSet<NSString *> *_names;
    int32_t _resolved;
}

static void registered(DNSServiceRef ref, DNSServiceFlags flags, DNSServiceErrorType error,
                       const char *name, const char *type, const char *domain, void *context) {
    NearLocalServices *owner = (__bridge NearLocalServices *)context;
    if (owner->_service != ref) return;
    if (error) owner->_failure = error;
    owner->_published = error == kDNSServiceErr_NoError;
}

static void checked(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                    const char *name, const char *type, const char *domain, void *context) {
    NearLocalServices *owner = (__bridge NearLocalServices *)context;
    if (owner->_check != ref) return;
    if (error) { owner->_failure = error; return; }
    if ((flags & kDNSServiceFlagsAdd) && name && [owner->_offerName isEqualToString:@(name)])
        owner->_discovered = YES;
}

static void resolved(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                     const char *fullName, const char *host, uint16_t port,
                     uint16_t length, const unsigned char *txt, void *context) {
    NearLocalServices *owner = (__bridge NearLocalServices *)context;
    if (owner->_resolver != ref) return;
    if (error) owner->_failure = error;
    else owner->_resolved = ntohs(port);
}

static void found(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index, DNSServiceErrorType error,
                  const char *name, const char *type, const char *domain, void *context) {
    NearLocalServices *owner = (__bridge NearLocalServices *)context;
    if (owner->_service != ref) return;
    if (error) { owner->_failure = error; return; }
    NSString *key = [NSString stringWithUTF8String:name];
    if (!key) return;
    if (flags & kDNSServiceFlagsAdd) [owner->_names addObject:key];
    else [owner->_names removeObject:key];
    if (owner->_resolver) DNSServiceRefDeallocate(owner->_resolver);
    owner->_resolver = NULL;
    owner->_resolved = 0;
    if (owner->_names.count != 1) return;
    owner->_failure = DNSServiceResolve(&owner->_resolver, 0, kDNSServiceInterfaceIndexLocalOnly,
                                        owner->_names.anyObject.UTF8String, type, domain, resolved, context);
    if (!owner->_failure)
        owner->_failure = DNSServiceSetDispatchQueue(owner->_resolver, dispatch_get_main_queue());
}

- (void)publish:(NSString *)name port:(uint16_t)port txt:(NSData *)txt {
    if (txt.length > UINT16_MAX) { _failure = kDNSServiceErr_BadParam; return; }
    const char *type = "_remotepairing-pairable-host._tcp";
    _offerName = [name copy];
    _failure = DNSServiceRegister(&_service, kDNSServiceFlagsNoAutoRename, kDNSServiceInterfaceIndexAny,
                                  name.UTF8String, type, "local.", NULL,
                                  htons(port), (uint16_t)txt.length, txt.bytes, registered, (__bridge void *)self);
    if (!_failure) _failure = DNSServiceSetDispatchQueue(_service, dispatch_get_main_queue());
    if (!_failure) _failure = DNSServiceBrowse(&_check, 0, kDNSServiceInterfaceIndexAny,
                                              type, "local.", checked, (__bridge void *)self);
    if (!_failure) _failure = DNSServiceSetDispatchQueue(_check, dispatch_get_main_queue());
}

- (void)browse {
    _names = [NSMutableSet set];
    _failure = DNSServiceBrowse(&_service, 0, kDNSServiceInterfaceIndexLocalOnly,
                                "_remotepairing._tcp", "local.", found, (__bridge void *)self);
    if (!_failure) _failure = DNSServiceSetDispatchQueue(_service, dispatch_get_main_queue());
}

- (int32_t)port { return _names.count > 1 ? -1 : _resolved; }
- (BOOL)policyDenied { return _failure == kDNSServiceErr_PolicyDenied; }

- (void)stop {
    if (_check) DNSServiceRefDeallocate(_check);
    _check = NULL;
    if (_resolver) DNSServiceRefDeallocate(_resolver);
    if (_service) DNSServiceRefDeallocate(_service);
    _resolver = _service = NULL;
}

- (void)dealloc { [self stop]; }
@end
