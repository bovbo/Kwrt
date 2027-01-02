# OpenWrt / Kwrt 软件包：homeip（源码在上级目录）
# 不重新打包 hiddify-core，依赖由 HomeProxy 的 hiddify-core 包提供。
include $(TOPDIR)/rules.mk

PKG_NAME:=homeip
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later
PKG_MAINTAINER:=laobing

PKG_BUILD_DEPENDS:=golang/host
PKG_BUILD_PARALLEL:=1
PKG_USE_MIPS16:=0

GO_PKG:=laobing-homeip-router
GO_PKG_BUILD_PKG:=$(GO_PKG)

include $(INCLUDE_DIR)/package.mk
include $(TOPDIR)/feeds/packages/lang/golang/golang-package.mk

define Package/homeip
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Web Servers/Proxies
  TITLE:=Laobing HomeIP router helper for HomeProxy
  URL:=https://github.com/zjh012600/laobing-homeip-windows
  DEPENDS:=$(GO_ARCH_DEPENDS) +hiddify-core +ca-bundle +luci-base
endef

define Package/homeip/description
  Node discovery (VPNGate free home broadband + WARP front), pair/subscription
  import and real-exit verification for HomeProxy (hiddify-core). No second
  proxy core.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ../*.go ../go.mod $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(call GoPackage/Build/Compile)
endef

define Package/homeip/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(GO_PKG_BUILD_BIN_DIR)/$(GO_PKG) $(1)/usr/bin/homeipd
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/homeip.init $(1)/etc/init.d/homeip
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/homeip.config $(1)/etc/config/homeip
	$(INSTALL_DIR) $(1)/etc/homeproxy/scripts
	$(INSTALL_BIN) ./homeproxy/generate_client.uc $(1)/etc/homeproxy/scripts/generate_client.uc
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_BIN) ./luci-app-homeip/root/usr/share/rpcd/ucode/luci.homeip $(1)/usr/share/rpcd/ucode/luci.homeip
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./luci-app-homeip/root/usr/share/luci/menu.d/luci-app-homeip.json $(1)/usr/share/luci/menu.d/luci-app-homeip.json
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./luci-app-homeip/root/usr/share/rpcd/acl.d/luci-app-homeip.json $(1)/usr/share/rpcd/acl.d/luci-app-homeip.json
	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/homeproxy
	$(INSTALL_DATA) ./luci-app-homeip/htdocs/luci-static/resources/view/homeproxy/homeip.js $(1)/www/luci-static/resources/view/homeproxy/homeip.js
endef

$(eval $(call BuildPackage,homeip))
