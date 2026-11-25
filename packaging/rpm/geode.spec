Name:           geode
Version:        0.16.0
Release:        1%{?dist}
Summary:        Geode Graph Database

License:        MIT
URL:            https://github.com/geode-db/geode
Source0:        %{name}-%{version}.tar.gz

BuildRequires:  openssl-devel
Requires:       openssl-libs
Requires(pre):  shadow-utils
Requires(post): systemd
Requires(preun): systemd
Requires(postun): systemd

%description
Geode is an enterprise-ready graph database with industry-leading
compliance and performance. Features include:
- 98.6% ISO/IEC 39075:2024 GQL compliance
- Transparent Data Encryption (TDE)
- Row-Level Security (RLS)
- Vector search with HNSW indexing
- QUIC+TLS transport

%prep
%setup -q

%build
make build

%install
rm -rf %{buildroot}

# Binary
install -D -m 755 zig-out/bin/geode %{buildroot}%{_bindir}/geode

# Systemd service
install -D -m 644 packaging/systemd/geode.service %{buildroot}%{_unitdir}/geode.service

# Directories
install -d -m 750 %{buildroot}%{_sharedstatedir}/geode
install -d -m 750 %{buildroot}%{_localstatedir}/log/geode
install -d -m 755 %{buildroot}%{_sysconfdir}/geode

# Default config
cat > %{buildroot}%{_sysconfdir}/geode/geode.conf << 'EOF'
# Geode Graph Database Configuration
# See: https://github.com/geode-db/geode

[server]
listen = 0.0.0.0:3141
data_dir = /var/lib/geode

[security]
# tls_cert = /etc/geode/server.crt
# tls_key = /etc/geode/server.key

[logging]
level = info
dir = /var/log/geode
EOF

%pre
# Create geode group and user
getent group geode >/dev/null || groupadd -r geode
getent passwd geode >/dev/null || \
    useradd -r -g geode -d %{_sharedstatedir}/geode -s /sbin/nologin \
    -c "Geode Graph Database" geode
exit 0

%post
%systemd_post geode.service

# Set ownership of directories
chown -R geode:geode %{_sharedstatedir}/geode
chown -R geode:geode %{_localstatedir}/log/geode

echo ""
echo "Geode Graph Database has been installed."
echo ""
echo "To start the service:"
echo "  sudo systemctl start geode"
echo ""
echo "To enable on boot:"
echo "  sudo systemctl enable geode"
echo ""
echo "Configuration file: %{_sysconfdir}/geode/geode.conf"
echo ""

%preun
%systemd_preun geode.service

%postun
%systemd_postun_with_restart geode.service

# Only remove user/group on complete uninstall (not upgrade)
if [ $1 -eq 0 ]; then
    # Don't remove user/group to preserve ownership of any remaining files
    # User can manually remove with: userdel geode && groupdel geode
    true
fi

%files
%license LICENSE
%doc README.md
%{_bindir}/geode
%{_unitdir}/geode.service
%dir %{_sysconfdir}/geode
%config(noreplace) %{_sysconfdir}/geode/geode.conf
%dir %attr(750, geode, geode) %{_sharedstatedir}/geode
%dir %attr(750, geode, geode) %{_localstatedir}/log/geode

%changelog
* Sat Jan 04 2025 Geode Team <team@geode-db.io> - 0.16.0-1
- Initial RPM package with systemd service management
- Added service enable/start/stop handling for install/upgrade/remove
