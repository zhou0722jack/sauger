// Sauger's pre-handshake check. No reads from the accepted socket and no
// fallback to a remote peer. The standard PairableHost PIN exchange follows.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

fn address(ip: IpAddr) -> Option<IpAddr> {
    let ip = ip.to_canonical();
    if ip.is_unspecified() || ip.is_multicast() || ip == IpAddr::V4(Ipv4Addr::BROADCAST) {
        return None;
    }
    Some(ip)
}

fn matches(local: SocketAddr, peer: SocketAddr, active: &[IpAddr]) -> bool {
    [local, peer].into_iter().all(|endpoint| {
        address(endpoint.ip()).is_some_and(|ip| active.contains(&ip))
    })
}

pub(super) fn allowed(local: std::io::Result<SocketAddr>, peer: std::io::Result<SocketAddr>) -> bool {
    let (Ok(local), Ok(peer)) = (local, peer) else { return false };
    let mut first = std::ptr::null_mut();
    // SAFETY: getifaddrs owns the list until the matching freeifaddrs. Only
    // inspect non-null IPv4/IPv6 addresses of active interfaces in that list.
    unsafe {
        if libc::getifaddrs(&mut first) != 0 || first.is_null() { return false; }
        let mut node = first;
        let mut active = Vec::new();
        while !node.is_null() {
            let entry = &*node;
            node = entry.ifa_next;
            let ptr = entry.ifa_addr;
            if ptr.is_null() || entry.ifa_flags & (libc::IFF_UP as u32) == 0 { continue; }
            let ip = match (*ptr).sa_family as i32 {
                libc::AF_INET => IpAddr::V4(Ipv4Addr::from((*ptr.cast::<libc::sockaddr_in>()).sin_addr.s_addr.to_ne_bytes())),
                libc::AF_INET6 => IpAddr::V6(Ipv6Addr::from((*ptr.cast::<libc::sockaddr_in6>()).sin6_addr.s6_addr)),
                _ => continue,
            };
            if let Some(valid) = address(ip) { active.push(valid); }
        }
        libc::freeifaddrs(first);
        matches(local, peer, &active)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_nonlocal_or_unverifiable_endpoints() {
        let local = "192.0.2.1:1234".parse().unwrap();
        let mapped = "[::ffff:192.0.2.1]:4567".parse().unwrap();
        let remote = "192.0.2.2:5678".parse().unwrap();
        let interfaces = [local_ip(local)];
        assert!(matches(local, mapped, &interfaces));
        assert!(!matches(local, remote, &interfaces));
        assert!(!matches(remote, local, &interfaces));
        assert!(!matches(local, local, &[]));
        assert!(!matches(local, "0.0.0.0:1".parse().unwrap(), &interfaces));
        assert!(!allowed(Err(std::io::ErrorKind::NotConnected.into()), Ok(local)));
    }
    fn local_ip(endpoint: SocketAddr) -> IpAddr { endpoint.ip() }
}
