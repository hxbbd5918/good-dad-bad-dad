include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-network-stability
PKG_VERSION:=1.3.2
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKGARCH:=all

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-network-stability
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=Good Dad Bad Dad - scheduled network stability testing
  DEPENDS:=+luci-base +rpcd-mod-file +jshn +ip-full +tc-full +kmod-sched-core +kmod-sched-prio +kmod-netem +kmod-sched-flower +kmod-ifb
endef

define Package/luci-app-network-stability/conffiles
/etc/config/network_stability
endef

define Build/Compile
endef

define Package/luci-app-network-stability/install
	$(CP) ./root/* $(1)/
	chmod 755 $(1)/etc/init.d/network-stability $(1)/usr/libexec/network-stability-* $(1)/usr/share/network-stability/*.sh
	echo '$(PKG_VERSION)' > $(1)/usr/share/network-stability/version
endef

define Package/luci-app-network-stability/postinst
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || {
  /etc/init.d/network-stability enable
  . /usr/share/network-stability/common.sh
  . /usr/share/network-stability/logging.sh
  ns_log_cron_sync add || exit 1
  rm -f /tmp/luci-indexcache
  /etc/init.d/rpcd restart
}
exit 0
endef

define Package/luci-app-network-stability/prerm
#!/bin/sh
[ -n "$$IPKG_INSTROOT" ] || {
  /etc/init.d/network-stability stop
  /etc/init.d/network-stability disable
  . /usr/share/network-stability/common.sh
  . /usr/share/network-stability/logging.sh
  ns_log_cron_sync remove || exit 1
}
exit 0
endef

$(eval $(call BuildPackage,luci-app-network-stability))
