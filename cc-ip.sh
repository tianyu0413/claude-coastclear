# 只接受探针已知的响应格式。用 macOS 自带的 Socket 规范化等价的 IPv6 写法。
canonical_ip() {
  /usr/bin/perl -MSocket=inet_pton,inet_ntop,AF_INET,AF_INET6 -e '
    my $ip = shift;
    my $family = index($ip, ":") >= 0 ? AF_INET6 : AF_INET;
    my $packed = inet_pton($family, $ip);
    exit 1 unless defined $packed;
    print inet_ntop($family, $packed);
  ' -- "$1"
}

same_family() {
  [[ "$1" == *:* && "$2" == *:* || "$1" == *.* && "$1" != *:* && "$2" == *.* && "$2" != *:* ]]
}
