// SPDX-License-Identifier: GPL-2.0 OR Apache-2.0
// Licensed under the Apache-2.0 license
/*
 * Minimal userspace kernel-API shims so tests/test_cfhcd.c can compile and
 * execute the exact unmodified caliptra_fpga_hcd.c driver on the host.
 */
#ifndef CFHCD_TEST_LINUX_STUBS_H
#define CFHCD_TEST_LINUX_STUBS_H

#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef uint16_t __le16;
typedef uint32_t __le32;
typedef unsigned int gfp_t;

#define __iomem
#define __force
#define __init
#define __exit
#define BIT(n) (1U << (n))

#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define min(a, b) ({ typeof(a) _a = (a); typeof(b) _b = (b); _a < _b ? _a : _b; })
#define max(a, b) ({ typeof(a) _a = (a); typeof(b) _b = (b); _a > _b ? _a : _b; })
#define min_t(type, a, b) ({ type _a = (type)(a); type _b = (type)(b); _a < _b ? _a : _b; })

#define container_of(ptr, type, member) \
	((type *)((char *)(ptr) - offsetof(type, member)))

#define IS_ERR(p) ((uintptr_t)(p) >= (uintptr_t)-4095)
#define PTR_ERR(p) ((long)(intptr_t)(p))
#define ERR_PTR(e) ((void *)(intptr_t)(e))

#define cpu_to_le16(x) ((__le16)(x))
#define cpu_to_le32(x) ((__le32)(x))
#define le32_to_cpu(x) ((u32)(x))

#define MODULE_DESCRIPTION(x)
#define MODULE_AUTHOR(x)
#define MODULE_LICENSE(x)
#define MODULE_PARM_DESC(name, desc)
#define module_param(name, type, perm)
#define module_init(fn) static const void *const _used_##fn __attribute__((unused)) = (const void *)(fn)
#define module_exit(fn) static const void *const _used_##fn __attribute__((unused)) = (const void *)(fn)

/* Simulated jiffies clock (HZ = 250 -> 4 ms per jiffy) */
#define HZ 250UL
static unsigned long test_jiffies = 1000;
#define jiffies test_jiffies

static inline unsigned long msecs_to_jiffies(unsigned int ms)
{
	return (ms * HZ + 999) / 1000;
}

static inline unsigned long usecs_to_jiffies(unsigned int us)
{
	return (us * HZ + 999999) / 1000000;
}

#define time_after(a, b) ((long)((b) - (a)) < 0)
#define time_before(a, b) time_after(b, a)
#define time_after_eq(a, b) ((long)((a) - (b)) >= 0)

/* Linked list */
struct list_head {
	struct list_head *next, *prev;
};

static inline void INIT_LIST_HEAD(struct list_head *list)
{
	list->next = list;
	list->prev = list;
}

static inline bool list_empty(const struct list_head *head)
{
	return head->next == head;
}

static inline void list_add_tail(struct list_head *entry, struct list_head *head)
{
	struct list_head *prev = head->prev;

	entry->next = head;
	entry->prev = prev;
	prev->next = entry;
	head->prev = entry;
}

static inline void list_del_init(struct list_head *entry)
{
	entry->prev->next = entry->next;
	entry->next->prev = entry->prev;
	INIT_LIST_HEAD(entry);
}

#define list_entry(ptr, type, member) container_of(ptr, type, member)
#define list_first_entry(ptr, type, member) list_entry((ptr)->next, type, member)
#define list_for_each_entry(pos, head, member) \
	for (pos = list_entry((head)->next, typeof(*pos), member); \
	     &pos->member != (head); \
	     pos = list_entry(pos->member.next, typeof(*pos), member))

/* Spinlocks */
typedef int spinlock_t;
#define spin_lock_init(l) do { *(l) = 0; } while (0)
#define spin_lock_irqsave(l, f) do { (void)(l); (f) = 0; } while (0)
#define spin_unlock_irqrestore(l, f) do { (void)(l); (void)(f); } while (0)

/* Memory allocation */
static inline void *kzalloc(size_t size, gfp_t flags)
{
	(void)flags;
	return calloc(1, size);
}

static inline void kfree(const void *p)
{
	free((void *)p);
}

/* Device / logging stubs */
struct device {
	const char *name;
};

static inline const char *dev_name(const struct device *dev)
{
	return dev ? dev->name : "test";
}

#define dev_info(dev, fmt, ...) do { (void)(dev); } while (0)
#define dev_warn(dev, fmt, ...) do { (void)(dev); } while (0)
#define dev_err(dev, fmt, ...) do { (void)(dev); } while (0)
#define dev_info_ratelimited(dev, fmt, ...) do { (void)(dev); } while (0)
#define dev_warn_ratelimited(dev, fmt, ...) do { (void)(dev); } while (0)

/* Workqueues & timers */
struct workqueue_struct {
	int queued;
};

struct work_struct {
	void (*func)(struct work_struct *work);
};

#define WQ_HIGHPRI 1
#define INIT_WORK(w, fn) do { (w)->func = (fn); } while (0)

static inline struct workqueue_struct *alloc_ordered_workqueue(const char *name, unsigned int flags)
{
	(void)name;
	(void)flags;
	return calloc(1, sizeof(struct workqueue_struct));
}

static inline void destroy_workqueue(struct workqueue_struct *wq)
{
	free(wq);
}

static inline bool queue_work(struct workqueue_struct *wq, struct work_struct *work)
{
	(void)work;
	if (wq)
		wq->queued++;
	return true;
}

static inline void flush_work(struct work_struct *work)
{
	(void)work;
}

struct timer_list {
	void (*func)(struct timer_list *t);
	unsigned long expires;
	bool active;
};

#define timer_setup(t, fn, flags) do { \
	(void)(flags); \
	(t)->func = (fn); \
	(t)->expires = 0; \
	(t)->active = false; \
} while (0)

#define from_timer(var, callback_timer, timer_fieldname) \
	container_of(callback_timer, typeof(*var), timer_fieldname)

static inline int mod_timer(struct timer_list *t, unsigned long expires)
{
	t->expires = expires;
	t->active = true;
	return 0;
}

static inline int del_timer_sync(struct timer_list *t)
{
	t->active = false;
	return 0;
}

/* Delays + MMIO hooks supplied by test_cfhcd.c */
static u32 test_mmio_readl(const void *addr);
static void test_mmio_writel(u32 val, void *addr);
static void test_usleep_range(unsigned long min_us, unsigned long max_us);

static inline u32 readl(const void *addr)
{
	return test_mmio_readl(addr);
}

static inline void writel(u32 val, void *addr)
{
	test_mmio_writel(val, addr);
}

static inline void usleep_range(unsigned long min_us, unsigned long max_us)
{
	test_usleep_range(min_us, max_us);
}

static inline void udelay(unsigned long us)
{
	(void)us;
}

#define readl_poll_timeout(addr, val, cond, sleep_us, timeout_us) ({ \
	unsigned long _elapsed = 0; \
	int _ret = 0; \
	for (;;) { \
		(val) = readl(addr); \
		if (cond) \
			break; \
		if (_elapsed >= (unsigned long)(timeout_us)) { \
			_ret = -ETIMEDOUT; \
			break; \
		} \
		usleep_range((sleep_us), (sleep_us)); \
		_elapsed += (sleep_us) ? (sleep_us) : 1; \
	} \
	_ret; \
})

/* Platform device stubs */
#define IORESOURCE_MEM 1

struct resource {
	unsigned long start;
	unsigned long end;
	unsigned long flags;
	const char *name;
};

static inline unsigned long resource_size(const struct resource *res)
{
	return res->end - res->start + 1;
}

struct platform_device {
	struct device dev;
	void *drvdata;
};

struct platform_driver {
	int (*probe)(struct platform_device *);
	int (*remove)(struct platform_device *);
	struct {
		const char *name;
	} driver;
};

static inline void platform_set_drvdata(struct platform_device *pdev, void *data)
{
	pdev->drvdata = data;
}

static inline void *platform_get_drvdata(struct platform_device *pdev)
{
	return pdev->drvdata;
}

static inline struct resource *platform_get_resource(struct platform_device *pdev,
						     unsigned int type, unsigned int num)
{
	(void)pdev;
	(void)type;
	(void)num;
	return NULL;
}

static inline void *devm_ioremap_resource(struct device *dev, const struct resource *res)
{
	(void)dev;
	(void)res;
	return ERR_PTR(-ENODEV);
}

static inline int platform_driver_register(struct platform_driver *drv)
{
	(void)drv;
	return 0;
}

static inline void platform_driver_unregister(struct platform_driver *drv)
{
	(void)drv;
}

static inline struct platform_device *platform_device_register_simple(const char *name,
								      int id,
								      const struct resource *res,
								      unsigned int num)
{
	(void)name;
	(void)id;
	(void)res;
	(void)num;
	return ERR_PTR(-ENODEV);
}

static inline void platform_device_unregister(struct platform_device *pdev)
{
	(void)pdev;
}

/* USB core / HCD stubs */
#define PIPE_ISOCHRONOUS 0
#define PIPE_INTERRUPT   1
#define PIPE_CONTROL     2
#define PIPE_BULK        3

#define USB_DIR_OUT 0x00
#define USB_DIR_IN  0x80

#define USB_SPEED_FULL 2
#define USB_SPEED_HIGH 3

#define URB_SHORT_NOT_OK 0x0001
#define URB_ZERO_PACKET  0x0040

#define USB_DT_HUB 0x29
#define HUB_CHAR_INDV_PORT_LPSM 0x0001
#define HUB_CHAR_NO_OCPM        0x0010

#define USB_PORT_STAT_CONNECTION   0x0001
#define USB_PORT_STAT_ENABLE       0x0002
#define USB_PORT_STAT_RESET        0x0010
#define USB_PORT_STAT_POWER        0x0100
#define USB_PORT_STAT_LOW_SPEED    0x0200
#define USB_PORT_STAT_HIGH_SPEED   0x0400
#define USB_PORT_STAT_C_CONNECTION 0x0001
#define USB_PORT_STAT_C_ENABLE     0x0002
#define USB_PORT_STAT_C_RESET      0x0010

#define USB_PORT_FEAT_ENABLE       1
#define USB_PORT_FEAT_SUSPEND      2
#define USB_PORT_FEAT_RESET        4
#define USB_PORT_FEAT_POWER        8
#define USB_PORT_FEAT_C_CONNECTION 16
#define USB_PORT_FEAT_C_ENABLE     17
#define USB_PORT_FEAT_C_SUSPEND    18
#define USB_PORT_FEAT_C_OVER_CURRENT 19
#define USB_PORT_FEAT_C_RESET      20

#define GetHubDescriptor 0xa006
#define GetHubStatus     0xa000
#define GetPortStatus    0xa300
#define SetPortFeature   0x2303
#define ClearPortFeature 0x2301
#define ClearHubFeature  0x2001
#define SetHubFeature    0x2003

#define HCD_MEMORY 0x0001
#define HCD_USB2   0x0020
#define HC_STATE_RUNNING 0x11

struct usb_ctrlrequest {
	u8 bRequestType;
	u8 bRequest;
	__le16 wValue;
	__le16 wIndex;
	__le16 wLength;
};

struct usb_hub_descriptor {
	u8 bDescLength;
	u8 bDescriptorType;
	u8 bNbrPorts;
	__le16 wHubCharacteristics;
	u8 bPwrOn2PwrGood;
	u8 bHubContrCurrent;
	union {
		struct {
			u8 DeviceRemovable[2];
		} hs;
	} u;
};

struct usb_host_endpoint {
	int unused;
};

struct usb_device {
	int speed;
	unsigned int maxpacket[2][16];
	unsigned int toggle[2];
};

struct urb {
	struct usb_device *dev;
	unsigned int pipe;
	unsigned int transfer_flags;
	void *transfer_buffer;
	u32 transfer_buffer_length;
	u32 actual_length;
	unsigned char *setup_packet;
	int interval;
	int unlinked;
	void *hcpriv;
};

struct usb_bus {
	struct device *controller;
	unsigned int sg_tablesize;
};

struct usb_hcd {
	struct usb_bus self;
	int state;
	int uses_new_polling;
	unsigned long rsrc_start;
	unsigned long rsrc_len;
	void *regs;
	unsigned long hcd_priv[64];
};

struct hc_driver {
	const char *description;
	const char *product_desc;
	size_t hcd_priv_size;
	unsigned int flags;
	int (*reset)(struct usb_hcd *);
	int (*start)(struct usb_hcd *);
	void (*stop)(struct usb_hcd *);
	int (*get_frame_number)(struct usb_hcd *);
	int (*urb_enqueue)(struct usb_hcd *, struct urb *, gfp_t);
	int (*urb_dequeue)(struct usb_hcd *, struct urb *, int);
	void (*endpoint_disable)(struct usb_hcd *, struct usb_host_endpoint *);
	int (*hub_status_data)(struct usb_hcd *, char *);
	int (*hub_control)(struct usb_hcd *, u16, u16, u16, char *, u16);
};

static inline unsigned int cfhcd_make_pipe(u8 type, u8 addr, u8 ep, bool is_in)
{
	return ((unsigned int)type << 30) | ((unsigned int)(addr & 0x7F) << 8) |
	       ((unsigned int)(ep & 0x0F) << 15) | (is_in ? USB_DIR_IN : USB_DIR_OUT);
}

#define usb_pipetype(pipe)     (((pipe) >> 30) & 3U)
#define usb_pipedevice(pipe)   (((pipe) >> 8) & 0x7FU)
#define usb_pipeendpoint(pipe) (((pipe) >> 15) & 0x0FU)
#define usb_pipein(pipe)       (((pipe) & USB_DIR_IN) != 0)
#define usb_pipeint(pipe)      (usb_pipetype(pipe) == PIPE_INTERRUPT)

static inline unsigned int usb_maxpacket(struct usb_device *udev, unsigned int pipe)
{
	int is_out = !usb_pipein(pipe);
	return udev->maxpacket[is_out][usb_pipeendpoint(pipe)];
}

static inline bool usb_gettoggle(struct usb_device *udev, u8 ep, int out)
{
	return (udev->toggle[out ? 1 : 0] >> ep) & 1U;
}

static inline void usb_settoggle(struct usb_device *udev, u8 ep, int out, bool bit)
{
	if (bit)
		udev->toggle[out ? 1 : 0] |= (1U << ep);
	else
		udev->toggle[out ? 1 : 0] &= ~(1U << ep);
}

static inline bool usb_disabled(void)
{
	return false;
}

static inline struct usb_hcd *usb_create_hcd(const struct hc_driver *drv,
					     struct device *dev, const char *bus_name)
{
	(void)drv;
	(void)dev;
	(void)bus_name;
	return NULL;
}

static inline void usb_put_hcd(struct usb_hcd *hcd)
{
	(void)hcd;
}

static inline int usb_add_hcd(struct usb_hcd *hcd, unsigned int irq, unsigned long flags)
{
	(void)hcd;
	(void)irq;
	(void)flags;
	return 0;
}

static inline void usb_remove_hcd(struct usb_hcd *hcd)
{
	(void)hcd;
}

static inline void usb_hcd_poll_rh_status(struct usb_hcd *hcd)
{
	(void)hcd;
}

/* Giveback / link callbacks supplied by test_cfhcd.c */
static int test_link_urb(struct usb_hcd *hcd, struct urb *urb);
static void test_unlink_urb(struct usb_hcd *hcd, struct urb *urb);
static int test_check_unlink(struct usb_hcd *hcd, struct urb *urb, int status);
static void test_giveback_urb(struct usb_hcd *hcd, struct urb *urb, int status);

static inline int usb_hcd_link_urb_to_ep(struct usb_hcd *hcd, struct urb *urb)
{
	return test_link_urb(hcd, urb);
}

static inline void usb_hcd_unlink_urb_from_ep(struct usb_hcd *hcd, struct urb *urb)
{
	test_unlink_urb(hcd, urb);
}

static inline int usb_hcd_check_unlink_urb(struct usb_hcd *hcd, struct urb *urb, int status)
{
	return test_check_unlink(hcd, urb, status);
}

static inline void usb_hcd_giveback_urb(struct usb_hcd *hcd, struct urb *urb, int status)
{
	test_giveback_urb(hcd, urb, status);
}

#endif
