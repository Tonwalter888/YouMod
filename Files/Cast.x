// Fix Cast-to-TV without com.apple.developer.networking.multicast (YouTube 20.21.6 & 21.51.1).
// Bypass the raw UDP SSDP probe that fails with EHOSTUNREACH and loops the Local Network prompt.
// Return 1 (authorized) from lastKnownPermissionsStatus so 20.21.6's reliability-fixes flag can't flip it to 2.
%hook MDXLocalNetworkPermissions
- (BOOL)localNetworkPermissionCheckRequired { return NO; }
- (NSInteger)lastKnownPermissionsStatus { return 1; }
- (NSInteger)sendMSearchRequest { return 1; }
%end

%hook MDXLocalNetworkPermissionsImpl
- (BOOL)localNetworkPermissionCheckRequired { return NO; }
- (NSInteger)sendMSearchRequest { return 1; }
- (NSInteger)lastKnownPermissionsStatus { return 1; }
%end

// Keep Cast discovery on Bonjour (NSNetServiceBrowser) instead of raw multicast mDNS.
%hook GCKCastOptions
- (void)setCustomMulticastEnabled:(BOOL)enabled { %orig(NO); }
%end