// SPDX-License-Identifier: GPL-3.0-only
// Swift/Objective-C bridging header for the hotd0g sandbox-escape shim.
#import <Foundation/Foundation.h>
#import "Hotd0gShim.h"

// Exposed by Hotd0gShim.m but omitted from its public header.
NSDictionary *hd_inode_sweep(unsigned long long maxInodes, double seconds);
