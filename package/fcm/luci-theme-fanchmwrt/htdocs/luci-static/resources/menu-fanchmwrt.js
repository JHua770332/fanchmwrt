'use strict';
'require baseclass';
'require poll';
'require request';
'require ui';

return baseclass.extend({
	menuIcons: {
		'fwx_network': 'fwx_network',
		'fwx_network_service': 'fwx_network_service',
		'fwx_wireless': 'fwx_wireless',
		'fwx_parental_control': 'fwx_parental_control',
		'fwx_advance': 'fwx_advance',
		'fwx_services': 'fwx_services',
		'fwx_dashboard': 'fwx_dashboard',
		'fwx_internet_record': 'fwx_internet_record',
		'fwx_user': 'fwx_user',
		'fwx_monitor': 'fwx_monitor',
		'fwx_app_center': 'fwx_app_center',
		'fwx_tools': 'fwx_tools',
		'fwx_games': 'fwx_games',
		'fwx_cloud_service': 'fwx_cloud_service',
		'fwx_ac': 'fwx_ac',
		'modem': 'fwx_tower',
		'qmodem': 'fwx_chip'
	},
	defaultIcon: 'default',
	menuTitle(child) {
		// QModem 的 admin/modem 菜单在界面统一显示为 "蜂窝设置"
		if (child && child.name === 'modem')
			return '蜂窝设置';
		// 蜂窝设置下的 QModem 子菜单显示为 "模组管理"
		if (child && child.name === 'qmodem')
			return '模组管理';
		// 服务选项 (一级菜单, 位于高级设置之上)
		if (child && child.name === 'fwx_services')
			return '服务选项';
		return _(child.title);
	},
	__init__() {
		this.serviceView = this.initServiceView();
		ui.menu.load().then(L.bind(this.render, this));
	},

	// 卡片和标签使用片段标记，插件仍收到原来的 LuCI 路径和表单参数。
	// 插件自己生成的编辑链接、保存后重定向不带标记，仅在本标签页内沿用同一插件的模式。
	initServiceView() {
		const path = L.env.dispatchpath;
		const root = path[0] === 'admin' && path.length >= 3 ? path.slice(0, 3).join('/') : null;
		const key = 'fwx-service-root';
		const marked = window.location.hash === '#fwx-service';
		const previous = sessionStorage.getItem(key);
		const active = !!root && (marked || previous === root);
		if (active && previous !== root)
			ui.menu.flushCache();

		const remember = () => {
			if (active)
				sessionStorage.setItem(key, root);
			else
				sessionStorage.removeItem(key);
		};
		remember();
		// 前进/后退可能直接恢复缓存页面，届时不会再次执行 __init__。
		window.addEventListener('pageshow', (event) => {
			if (event.persisted)
				remember();
		});
		return active;
	},

	render(tree) {
		this.renderModeMenu(tree);
		this.renderCategoryNav();
		this.renderBreadcrumb(tree);
		this.setup_mobile_menu();
		this.setup_content_scrollbar();
		this.switchCategory(this.activeCategory());

		let node = tree;
		let url = '';
		for (let i = 0; i < 3 && node && L.env.dispatchpath.length >= 3; i++) {
			node = node.children && node.children[L.env.dispatchpath[i]];
			url += (url ? '/' : '') + L.env.dispatchpath[i];
		}
		if (node && L.env.dispatchpath.length >= 3)
			this.renderTabMenu(node, url, 0);
	},

	setup_content_scrollbar() {
		const content = document.getElementById('maincontent');
		if (!content)
			return;
		let hide_timer;
		const show_scrollbar = () => {
			content.classList.add('scrollbar_active');
			clearTimeout(hide_timer);
			hide_timer = setTimeout(() => content.classList.remove('scrollbar_active'), 1000);
		};
		content.addEventListener('scroll', show_scrollbar, { passive: true });
		content.addEventListener('wheel', show_scrollbar, { passive: true });
	},

	setup_mobile_menu() {
		const toggle = document.querySelector('.mobile-menu-toggle');
		const sidebar = document.querySelector('.sidebar-nav');
		const media_query = window.matchMedia('(max-width: 768px)');
		const set_open = (open) => {
			sidebar.classList.toggle('mobile-open', open);
			toggle.setAttribute('aria-expanded', String(open));
		};
		toggle.addEventListener('click', () => set_open(!sidebar.classList.contains('mobile-open')));
		document.addEventListener('click', (event) => {
			if (!sidebar.contains(event.target) && !toggle.contains(event.target))
				set_open(false);
		});
		document.addEventListener('keydown', (event) => {
			if (event.key === 'Escape' && sidebar.classList.contains('mobile-open')) {
				set_open(false);
				toggle.focus();
			}
		});
		media_query.addEventListener('change', () => set_open(false));
	},

	renderCellular() {
		const span = (name, text = '') => E('span', { 'class': 'cell-' + name }, [text]);
		const carrier = span('operator', '--');
		const rat = span('rat', '--');
		const network = E('div', { 'class': 'cell-network' }, [carrier, rat]);
		const band = span('band', '--');
		const bw = span('width');
		const slot = span('slot', '--');
		const sim = span('state');
		const signal = (key, limits) => {
			const value = span('value', '--');
			const grade = span('grade');
			const ring = key === 'RSRP';
			const label = span('label', ring ? 'RSRP dBm' : key);
			const unit = span('unit');
			const el = E('div', { 'class': ring ? 'cell-power' : 'cell-stat' }, ring
				? [value, E('div', {}, [grade, label])]
				: [E('div', {}, [label, grade]), E('div', {}, [value, unit])]);
			return { el, update(v) {
				const valid = /^-?\d+(\.\d+)?$/.test(v);
				const level = valid ? limits.filter(n => Number(v) >= n).length : -1;
				el.setAttribute('data-level', level);
				value.textContent = valid ? String(v) : '--';
				grade.textContent = ['较差', '一般', '良好', '优秀'][level] || '';
				if (ring) {
					const percent = valid ? Math.max(0, Math.min(100, (Number(v) + 130) * 100 / 60)) : 0;
					value.style.setProperty('--signal', Math.round(percent) + '%');
				} else {
					unit.textContent = valid ? ' dB' : '';
				}
			} };
		};
		const rsrq = signal('RSRQ', [-15, -12, -10]);
		const sinr = signal('SINR', [0, 10, 20]);
		const rsrp = signal('RSRP', [-110, -95, -80]);
		const bar = E('div', { 'class': 'top-cellular', 'role': 'group', 'aria-label': '蜂窝网络状态' }, [
			network,
			rsrq.el, sinr.el,
			E('div', { 'class': 'cell-spectrum' }, [
				span('label', '频段 / 带宽'), E('div', {}, [band, bw])
			]),
			E('div', { 'class': 'cell-sim' }, [
				E('div', {}, [span('label', 'SIM'), sim]), slot
			]),
			rsrp.el
		]);

		const operatorName = (name) => {
			if (/^(4600[02478]|46013|China Mobile|CMCC|CHN-CMCC)$/i.test(name)) return '中国移动';
			if (/^(4600[169]|46010|China Unicom|CUCC|UNICOM|CHN-UNICOM)$/i.test(name)) return '中国联通';
			if (/^(4600[35]|4601[12]|China Telecom|CTCC|TELECOM|CHN-CT)$/i.test(name)) return '中国电信';
			if (/^(4601[56]|China Broadnet|CBN)$/i.test(name)) return '中国广电';
			return name || '--';
		};
		const update = (data = {}) => {
			const s = data.ok ? data : {};
			carrier.textContent = operatorName(s.operator);
			carrier.title = carrier.textContent;
			network.setAttribute('data-unicom', carrier.textContent === '中国联通');
			rat.textContent = s.rat === 'NR5G-SA' ? '5G SA' : s.rat === 'NR5G-NSA' ? '5G NSA' : s.rat || '--';
			band.textContent = /^\d+$/.test(s.band) ? (s.rat === 'LTE' ? 'B' : 'n') + s.band : '--';
			bw.textContent = /^\d+(\.\d+)?$/.test(s.bw) ? ' ' + s.bw + ' MHz' : band.textContent === '--' ? '' : ' / --';
			slot.textContent = data.slot || '--';
			sim.textContent = data.ok ? '正常' : data.state || '';
			sim.setAttribute('data-ready', !!data.ok);
			rsrq.update(s.rsrq);
			sinr.update(s.sinr);
			rsrp.update(s.rsrp);
		};

		// LuCI 轮询会等待请求完成。重建导航时移除上一条任务。
		if (this.cellPoll)
			poll.remove(this.cellPoll);
		this.cellPoll = () => {
			if (document.hidden)
				return;
			return request.get(L.url('admin', 'modem', 'cell_status'), { timeout: 4500 })
				.then(res => res.ok ? res.json() : null)
				.then(data => update(data || {}))
				.catch(() => update());
		};
		poll.add(this.cellPoll, 5);
		return bar;
	},

	activeCategory() {
		const section = this.serviceView ? 'fwx_services' : L.env.dispatchpath && L.env.dispatchpath[1];
		return section
			? (this.getMenuCategory(section) === 'menu-item-basic' ? 'basic' : 'advanced')
			: localStorage.getItem('luci-menu-category') || 'basic';
	},

	renderCategoryNav() {
		const savedCategory = this.activeCategory();
		
		const titleText = (
			(L && L.env && L.env.hostname) ||
			(document.querySelector('header a.brand') && document.querySelector('header a.brand').textContent || '').trim() ||
			'FanchmWrt'
		);
		const brandElement = E('a', { 'class': 'top-navbar-brand', 'href': L.url('admin', 'fwx_dashboard') }, [
			E('span', { 'class': 'top-navbar-title' }, [titleText])
		]);
		brandElement.addEventListener('click', function() {
			localStorage.setItem('luci-menu-category', 'basic');
		});
		document.querySelector('.sidebar_brand').addEventListener('click', function() {
			localStorage.setItem('luci-menu-category', 'basic');
		});
		
		const createModeItem = (category, title, href) => {
			const item = E('li', {
				'class': 'mode-item' + (savedCategory === category ? ' active' : ''),
				'data-category': category
			}, [
				E('a', { 'href': href }, [
					E('span', { 'class': 'mode-check', 'aria-hidden': 'true' }),
					E('span', { 'class': 'mode-title' }, [_(title)])
				])
			]);

			item.querySelector('a').addEventListener('click', function() {
				localStorage.setItem('luci-menu-category', category);
			});

			return item;
		};

		const modeMenu = E('div', { 'class': 'top-user-menu top-mode-menu' }, [
			E('button', {
				'class': 'top-user-button top-more-button',
				'type': 'button',
				'aria-label': _('Mode menu')
			}, [
				E('span', { 'class': 'mode_button_label' }, [savedCategory === 'advanced' ? _('Advanced Mode') : _('Normal Mode')]),
				E('span', { 'class': 'top-more-icon' }, ['⋮'])
			]),
			E('ul', { 'class': 'top-user-dropdown top-mode-dropdown' }, [
				createModeItem('basic', 'Normal Mode', L.url('admin', 'fwx_dashboard')),
				createModeItem('advanced', 'Advanced Mode', L.url('admin', 'status', 'overview'))
			])
		]);

		const userMenu = E('div', { 'class': 'top-user-menu top-profile-menu' }, [
			E('button', {
				'class': 'top-user-button',
				'type': 'button',
				'aria-label': _('User menu')
			}, [
				E('span', { 'class': 'top-user-icon', 'aria-hidden': 'true' })
			]),
			E('ul', { 'class': 'top-user-dropdown top-profile-dropdown' }, [
				E('li', { 'class': 'theme-item' }, [
					E('a', { 'href': L.url('admin', savedCategory === 'advanced' ? 'system' : 'fwx_advance', 'themes') }, ['主题设置'])
				]),
				E('li', { 'class': 'system-item' }, [
					E('a', { 'href': L.url('admin', 'system', 'reboot') }, [_('Device Reboot')])
				]),
				E('li', { 'class': 'system-item' }, [
					E('a', { 'href': L.url('admin', 'system', 'flash') }, [_('System Upgrade')])
				]),
				E('li', { 'class': 'system-item' }, [
					E('a', { 'href': L.url('admin', 'system', 'admin') }, [_('Change Password')])
				]),
				E('li', { 'class': 'logout-item' }, [
					E('a', { 'href': '#' }, [_('Logout')])
				])
			])
		]);

		const closeTopMenus = () => {
			userMenu.classList.remove('open');
			modeMenu.classList.remove('open');
		};

		const userBtn = userMenu.querySelector('.top-user-button');
		userBtn.addEventListener('click', function(ev) {
			ev.preventDefault();
			ev.stopPropagation();
			const shouldOpen = !userMenu.classList.contains('open');
			closeTopMenus();
			if (shouldOpen) {
				userMenu.classList.add('open');
			}
		});

		const modeBtn = modeMenu.querySelector('.top-more-button');
		modeBtn.addEventListener('click', function(ev) {
			ev.preventDefault();
			ev.stopPropagation();
			const shouldOpen = !modeMenu.classList.contains('open');
			closeTopMenus();
			if (shouldOpen) {
				modeMenu.classList.add('open');
			}
		});

		userMenu.querySelectorAll('.system-item a').forEach((link) => {
			link.addEventListener('click', function() {
				localStorage.setItem('luci-menu-category', 'advanced');
				closeTopMenus();
			});
		});

		const logoutLink = userMenu.querySelector('.logout-item a');
		logoutLink.addEventListener('click', function(ev) {
			ev.preventDefault();
			ev.stopPropagation();
			closeTopMenus();
			window.dispatchEvent(new CustomEvent('logout', {
				detail: { source: 'top-profile-menu' }
			}));
			window.location.href = L.url('admin', 'logout');
		});

		document.addEventListener('click', function(ev) {
			if (!userMenu.contains(ev.target) && !modeMenu.contains(ev.target)) {
				closeTopMenus();
			}
		});

		document.addEventListener('keydown', function(ev) {
			if (ev.key === 'Escape') {
				closeTopMenus();
			}
		});

		const topNavbarContent = E('div', { 'class': 'top-navbar-content' }, [
			E('button', {
				'class': 'mobile-menu-toggle', 'type': 'button',
				'aria-label': _('Menu'), 'aria-controls': 'theme-sidebar',
				'aria-expanded': 'false'
			}, ['☰']),
			brandElement,
			E('div', { 'class': 'top_navbar_context' }, [document.title]),
			document.body.dataset.board === 'zhixin,zx7981pm' ? this.renderCellular() : '',
			E('div', { 'class': 'top-navbar-right' }, [userMenu, modeMenu])
		]);
		const topNavbar = E('div', { 'class': 'top-navbar' }, [topNavbarContent]);

		const existing_navbar = document.querySelector('.top-navbar');
		if (existing_navbar)
			existing_navbar.remove();
		document.body.insertBefore(topNavbar, document.body.firstChild);
	},
	

	renderBreadcrumb(tree) {
		if (!L.env.dispatchpath || L.env.dispatchpath.length === 0) {
			return;
		}

		const breadcrumbItems = [];
		let currentNode = tree;

		for (let i = 0; i < L.env.dispatchpath.length && currentNode; i++) {
			const pathSegment = L.env.dispatchpath[i];
			
			if (currentNode.children && currentNode.children[pathSegment]) {
				currentNode = currentNode.children[pathSegment];
				
				if (i === 0 && pathSegment === 'admin') {
					const homeItem = E('li', { 'class': 'home-item' }, [
						E('a', { 'href': L.url('admin', 'fwx_dashboard'), 'title': _('Home'), 'aria-label': _('Home') }, [
							E('span', { 'class': 'home-icon', 'aria-hidden': 'true' }, ['🏠'])
						])
					]);
					breadcrumbItems.push(homeItem);
				} else if (this.serviceView && i === 1) {
					breadcrumbItems.push(E('li', {}, [
						E('a', { 'href': L.url('admin', 'fwx_services') }, ['服务选项'])
					]));
				} else if (currentNode.title) {
					const breadcrumbItem = E('li', {}, [
						E('span', {}, [this.menuTitle(currentNode)])
					]);
					
					breadcrumbItems.push(breadcrumbItem);
				}
			}
		}

		if (breadcrumbItems.length === 0) {
			return;
		}

		const breadcrumbContainer = E('div', { 'class': 'breadcrumb-container' }, [
			E('ol', { 'class': 'breadcrumb' }, breadcrumbItems)
		]);
		const navbar_context = document.querySelector('.top_navbar_context');
		if (navbar_context) {
			const navbar_breadcrumb = breadcrumbContainer.firstElementChild.cloneNode(true);
			navbar_breadcrumb.lastElementChild.setAttribute('aria-current', 'page');
			navbar_context.replaceChildren(navbar_breadcrumb);
		}

		const mainContent = document.querySelector('#maincontent') || document.querySelector('.main');
		if (mainContent) {
			const existingBreadcrumb = mainContent.querySelector('.breadcrumb-container');
			if (existingBreadcrumb) {
				existingBreadcrumb.remove();
			}
			
			mainContent.insertBefore(breadcrumbContainer, mainContent.firstChild);
		}
	},

	switchCategory(category) {
		const mode_label = document.querySelector('.mode_button_label');
		if (mode_label)
			mode_label.textContent = category === 'advanced' ? _('Advanced Mode') : _('Normal Mode');
		document.querySelectorAll('.top-user-dropdown .mode-item').forEach((item) => {
			item.classList.toggle('active', item.getAttribute('data-category') === category);
		});
		document.querySelectorAll('#topmenu > li').forEach((item) => {
			item.hidden = !item.classList.contains('menu-item-' + category);
		});
		localStorage.setItem('luci-menu-category', category);
	},

	getMenuCategory(menuName) {
		const normalizedName = (menuName || '').toLowerCase();
		// 普通模式 (侧栏): fwx_* 一级菜单 (含 fwx_services 服务选项, order 88 排在 fwx_advance 90 之前) 与 modem
		// QModem 的菜单挂在 admin/modem 下, 归入普通模式, 方便在 fwx_dashboard 直接看到
		if (normalizedName.startsWith('fwx') || normalizedName === 'modem') {
			return 'menu-item-basic';
		}
		return 'menu-item-advanced';
	},

	renderTabMenu(tree, url, level) {
		level = level || 0;
		
		const container = document.querySelector('#tabmenu');
		const ul = E('ul', { 'class': 'tabs' });
		const children = ui.menu.getChildren(tree);
		let activeNode = null;

		children.forEach(child => {
			const isActive = (L.env.dispatchpath[3 + level] == child.name);
			const activeClass = isActive ? ' active' : '';
			const className = 'tabmenu-item-%s %s'.format(child.name, activeClass);

			const href = L.url(url, child.name) + (this.serviceView ? '#fwx-service' : '');
			ul.appendChild(E('li', { 'class': className }, [
				E('a', { 'href': href }, [ this.menuTitle(child) ] )]));

			if (isActive)
				activeNode = child;
		});

		if (ul.children.length == 0)
			return E([]);

		container.appendChild(ul);
		container.style.display = '';

		if (activeNode)
			this.renderTabMenu(activeNode, url + '/' + activeNode.name, level + 1);

		return ul;
	},

	renderMainMenu(tree, url, level) {
		level = level || 0;
		const ul = level === 0 ? document.querySelector('#topmenu') : E('ul', { 'class': 'dropdown-menu' });
		if (level > 1)
			return ul;
		ui.menu.getChildren(tree).forEach((child) => {
			const submenu = this.renderMainMenu(child, url + '/' + child.name, level + 1);
			const has_submenu = level === 0 && submenu.children.length > 0;
			const is_active = this.serviceView
				? level === 0 && child.name === 'fwx_services'
				: L.env.dispatchpath[level + 1] === child.name && L.env.dispatchpath[level] === tree.name;
			const classes = level === 0 ? [this.getMenuCategory(child.name)] : [];
			if (has_submenu) classes.push('dropdown');
			if (is_active) {
				classes.push(has_submenu ? 'current_group' : 'active');
				if (has_submenu) classes.push('open');
			}
			let iconClass = '';
			if (level === 0)
				iconClass = 'menu-icon-' + (this.menuIcons[child.name] || this.defaultIcon);
			else if (this.menuIcons[child.name])
				iconClass = 'menu-icon-' + this.menuIcons[child.name];
			const link = E('a', {
				'class': [(has_submenu ? 'menu' : ''), iconClass].filter(Boolean).join(' '),
				'href': has_submenu ? '#' : L.url(url, child.name)
			}, [this.menuTitle(child)]);
			const li = E('li', { 'class': classes.join(' ') }, has_submenu ? [link, submenu] : [link]);
			if (has_submenu) {
				link.setAttribute('aria-expanded', String(is_active));
				link.addEventListener('click', (event) => {
					event.preventDefault();
					const open = !li.classList.contains('open');
					ul.querySelectorAll(':scope > .dropdown.open').forEach((item) => {
						item.classList.remove('open');
						item.querySelector('a.menu').setAttribute('aria-expanded', 'false');
					});
					li.classList.toggle('open', open);
					link.setAttribute('aria-expanded', String(open));
				});
			} else if (is_active) {
				link.setAttribute('aria-current', 'page');
			}
			ul.appendChild(li);
		});
		if (level === 0) ul.style.display = '';
		return ul;
	},

	renderModeMenu(tree) {
		const ul = document.querySelector('#modemenu');
		const menu = document.querySelector('#topmenu');
		ul.replaceChildren();
		menu.replaceChildren();
		ui.menu.getChildren(tree).forEach((child, index) => {
			const is_active = L.env.requestpath.length ? child.name === L.env.requestpath[0] : index === 0;
			ul.appendChild(E('li', { 'class': is_active ? 'active' : '' }, [
				E('a', { 'href': L.url(child.name) }, [this.menuTitle(child)])
			]));
			if (is_active) this.renderMainMenu(child, child.name);
		});
		ul.style.display = ul.children.length > 1 ? '' : 'none';
	}
});
