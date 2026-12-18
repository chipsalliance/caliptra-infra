// SPDX-License-Identifier: GPL-2.0 OR Apache-2.0
// Licensed under the Apache-2.0 license
/*
 * Focused host C regression harness exercising the exact caliptra_fpga_hcd.c
 * driver functions against a simulated caliptra_fpga_ulpi_host MMIO engine.
 */
#include "linux_stubs.h"

#include "../caliptra_fpga_hcd.c"

#define CHECK(cond) do { \
	if (!(cond)) { \
		fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #cond); \
		exit(1); \
	} \
} while (0)

/* ------------------------------------------------------------------------ */
/* Simulated MMIO host engine & USB core callbacks                          */
/* ------------------------------------------------------------------------ */

struct sim_pkt_resp {
	u8 expected_op;
	u8 expected_ep;
	bool check_toggle;
	bool expected_toggle;
	bool check_tx_len;
	unsigned int expected_tx_len;
	u8 rx_pid;
	u8 rx_data[CFHCD_MAX_PKT];
	unsigned int rx_len;
	bool timeout;
};

struct sim_giveback {
	struct urb *urb;
	int status;
	u32 actual_length;
};

struct sim_env {
	u32 ctrl;
	u32 status;
	u32 tx_buf[16];
	u32 rx_buf[16];
	u32 cmds_submitted;
	u32 cmds_dropped;
	u32 cmds_executed;
	bool race_auto_sof;	/* simulate pre-#98 Auto-SOF drop if AUTO_SOF_EN stays set */
	bool auto_sof_busy;
	bool stuck_busy_before_cmd;
	bool drop_power_on_cmd;
	struct cfhcd *active_cfhcd;

	struct sim_pkt_resp resps[64];
	unsigned int resp_head;
	unsigned int resp_tail;
	bool default_nak_ep_en;
	u8 default_nak_ep;
	unsigned int default_nak_count;

	unsigned long sleep_us_total;
	unsigned long sleep_us_rem;

	struct sim_giveback givebacks[16];
	unsigned int giveback_count;
};

static struct sim_env sim;
static u8 sim_mmio_base[CFHCD_REG_SIZE];

static void sim_reset(void)
{
	memset(&sim, 0, sizeof(sim));
	test_jiffies = 1000;
	sim.ctrl = CTRL_VBUS_VALID | CTRL_AUTO_SOF_EN;
	sim.status = ST_ULPI_INIT_DONE | ST_DEV_CONNECTED | ST_HS_ACTIVE;
}

static void sim_push_resp(struct sim_pkt_resp r)
{
	CHECK(sim.resp_tail < ARRAY_SIZE(sim.resps));
	sim.resps[sim.resp_tail++] = r;
}

static void sim_set_rx_bytes(const u8 *data, unsigned int len)
{
	unsigned int i;

	memset(sim.rx_buf, 0, sizeof(sim.rx_buf));
	for (i = 0; i < len; i += 4) {
		u32 w = 0;
		unsigned int n = min(4u, len - i);

		memcpy(&w, data + i, n);
		sim.rx_buf[i / 4] = w;
	}
}

static u32 test_mmio_readl(const void *addr)
{
	ptrdiff_t off = (const u8 *)addr - sim_mmio_base;

	if (off == CFHCD_MAGIC)
		return CFHCD_MAGIC_VALUE;
	if (off == CFHCD_CTRL)
		return sim.ctrl;
	if (off == CFHCD_STATUS) {
		u32 st = sim.status;

		if (sim.stuck_busy_before_cmd)
			return st | ST_BUSY;
		if (sim.auto_sof_busy) {
			/* Autonomous SOF finishes on the next poll leaving stale DONE/PID. */
			sim.auto_sof_busy = false;
			sim.status &= ~ST_BUSY;
			return st | ST_BUSY;
		}
		if (sim.race_auto_sof && !(st & ST_BUSY) && (sim.ctrl & CTRL_AUTO_SOF_EN)) {
			/*
			 * Pre-#98 RTL race: after software observes idle with
			 * CTRL_AUTO_SOF_EN still set, HL_AUTO_SOF starts before
			 * HOST_CMD arrives.
			 */
			sim.auto_sof_busy = true;
			sim.status |= ST_BUSY;
		}
		return st;
	}
	if (off >= CFHCD_RX_BUF && off < CFHCD_RX_BUF + CFHCD_MAX_PKT)
		return sim.rx_buf[(off - CFHCD_RX_BUF) / 4];
	return 0;
}

static void test_mmio_writel(u32 val, void *addr)
{
	ptrdiff_t off = (u8 *)addr - sim_mmio_base;

	if (off == CFHCD_CTRL) {
		sim.ctrl = val;
		return;
	}
	if (off >= CFHCD_TX_BUF && off < CFHCD_TX_BUF + CFHCD_MAX_PKT) {
		sim.tx_buf[(off - CFHCD_TX_BUF) / 4] = val;
		return;
	}
	if (off == CFHCD_CMD) {
		u8 op = val & 0x7;
		u8 ep = (val >> 16) & 0xF;
		bool toggle = !!(val & CMD_TOGGLE);
		unsigned int tx_len = (val >> 20) & 0x7F;
		struct sim_pkt_resp r;

		sim.cmds_submitted++;
		if (sim.drop_power_on_cmd && sim.active_cfhcd) {
			sim.active_cfhcd->powered = false;
			sim.ctrl = 0;
		}
		if (sim.auto_sof_busy) {
			/* Pre-#98 RTL silently drops HOST_CMD while busy in HL_AUTO_SOF. */
			sim.cmds_dropped++;
			return;
		}
		sim.cmds_executed++;

		if (sim.default_nak_ep_en && ep == sim.default_nak_ep) {
			sim.default_nak_count++;
			sim.status = (sim.status & ~(ST_BUSY | ST_TIMEOUT | (0xF << 8) | (0xFF << 12))) |
				     ST_DONE | ((u32)PID_NAK << 8);
			return;
		}

		CHECK(sim.resp_head < sim.resp_tail);
		r = sim.resps[sim.resp_head++];
		if (r.expected_op)
			CHECK(op == r.expected_op);
		CHECK(ep == r.expected_ep);
		if (r.check_toggle)
			CHECK(toggle == r.expected_toggle);
		if (r.check_tx_len)
			CHECK(tx_len == r.expected_tx_len);

		sim.status &= ~(ST_BUSY | ST_DONE | ST_TIMEOUT | (0xF << 8) | (0xFF << 12));
		sim.status |= ST_DONE;
		if (r.timeout) {
			sim.status |= ST_TIMEOUT;
		} else {
			sim.status |= ((u32)(r.rx_pid & 0xF) << 8) |
				      ((u32)(r.rx_len & 0xFF) << 12);
			if (r.rx_len)
				sim_set_rx_bytes(r.rx_data, r.rx_len);
		}
	}
}

static void test_usleep_range(unsigned long min_us, unsigned long max_us)
{
	unsigned long step = min_us ? min_us : max_us;

	sim.sleep_us_total += step;
	sim.sleep_us_rem += step;
	while (sim.sleep_us_rem >= 4000) {
		test_jiffies++;
		sim.sleep_us_rem -= 4000;
	}
}

static int test_link_urb(struct usb_hcd *hcd, struct urb *urb)
{
	(void)hcd;
	(void)urb;
	return 0;
}

static void test_unlink_urb(struct usb_hcd *hcd, struct urb *urb)
{
	(void)hcd;
	(void)urb;
}

static int test_check_unlink(struct usb_hcd *hcd, struct urb *urb, int status)
{
	(void)hcd;
	if (urb->unlinked)
		return -EBUSY;
	urb->unlinked = status;
	return 0;
}

static void test_giveback_urb(struct usb_hcd *hcd, struct urb *urb, int status)
{
	(void)hcd;
	CHECK(sim.giveback_count < ARRAY_SIZE(sim.givebacks));
	sim.givebacks[sim.giveback_count++] = (struct sim_giveback){
		.urb = urb,
		.status = status,
		.actual_length = urb->actual_length,
	};
}

static void init_test_hcd(struct usb_hcd *hcd, struct device *dev, struct workqueue_struct *wq)
{
	struct cfhcd *c;

	memset(hcd, 0, sizeof(*hcd));
	memset(dev, 0, sizeof(*dev));
	memset(wq, 0, sizeof(*wq));
	dev->name = "test-cfhcd";
	hcd->self.controller = dev;
	hcd->state = HC_STATE_RUNNING;

	c = hcd_to_cfhcd(hcd);
	c->hcd = hcd;
	c->regs = sim_mmio_base;
	c->powered = true;
	c->wq = wq;
	spin_lock_init(&c->lock);
	INIT_LIST_HEAD(&c->urb_queue);
	INIT_WORK(&c->work, cfhcd_work);
	timer_setup(&c->rh_timer, cfhcd_rh_poll, 0);
	timer_setup(&c->int_timer, cfhcd_int_timer, 0);
}

/* ------------------------------------------------------------------------ */
/* Regressions                                                              */
/* ------------------------------------------------------------------------ */

static void test_auto_sof_command_admission(void)
{
	struct usb_hcd hcd;
	struct device dev;
	struct workqueue_struct wq;
	struct cfhcd *c;
	u32 st = 0;

	/* 1. Pre-#98 Auto-SOF race window: disabling AUTO_SOF_EN prevents drop. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim.race_auto_sof = true;
	sim.status |= ST_DONE | ((u32)PID_DATA1 << 8); /* stale completion */
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_SETUP,
		.expected_ep = 0,
		.rx_pid = PID_ACK,
	});

	CHECK(cfhcd_exec(c, CMD_OP_SETUP | CMD_ADDR(1) | CMD_EP(0) | CMD_TXLEN(8), &st) == 0);
	CHECK(sim.cmds_submitted == 1);
	CHECK(sim.cmds_dropped == 0);
	CHECK(sim.cmds_executed == 1);
	CHECK(ST_RX_PID(st) == PID_ACK);
	CHECK(sim.ctrl == (CTRL_VBUS_VALID | CTRL_AUTO_SOF_EN));

	/* 2. Error exit path still restores CTRL_AUTO_SOF_EN. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim.stuck_busy_before_cmd = true;
	CHECK(cfhcd_exec(c, CMD_OP_IN | CMD_ADDR(1) | CMD_EP(0), &st) == -ETIMEDOUT);
	CHECK(sim.ctrl == (CTRL_VBUS_VALID | CTRL_AUTO_SOF_EN));

	/* 3. Concurrent port power-off is not clobbered on exit. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim.drop_power_on_cmd = true;
	sim.active_cfhcd = c;
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_SETUP,
		.expected_ep = 0,
		.rx_pid = PID_ACK,
	});
	CHECK(cfhcd_exec(c, CMD_OP_SETUP | CMD_ADDR(1) | CMD_EP(0) | CMD_TXLEN(8), &st) == 0);
	CHECK(sim.ctrl == 0);
}

static void test_interrupt_nak_yields_to_control_and_preserves_progress(void)
{
	struct usb_hcd hcd;
	struct device dev;
	struct workqueue_struct wq;
	struct cfhcd *c;
	struct usb_device udev = { .speed = USB_SPEED_HIGH };
	u8 int_buf[128] = { 0 };
	u8 ctrl_buf[8] = { 0 };
	struct usb_ctrlrequest setup = {
		.bRequestType = USB_DIR_IN,
		.bRequest = 0x06,
		.wLength = cpu_to_le16(4),
	};
	struct urb int_urb = { 0 };
	struct urb ctrl_urb = { 0 };
	unsigned long start_jiffies;

	/* A. NAKing interrupt URB yields immediately so queued control URB completes. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	udev.maxpacket[0][0] = 64;
	udev.maxpacket[1][0] = 64;
	udev.maxpacket[0][1] = 64;

	sim.default_nak_ep_en = true;
	sim.default_nak_ep = 1;

	/* Control SETUP + 4-byte DATA1 IN + DATA1 OUT STATUS */
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_SETUP, .expected_ep = 0, .rx_pid = PID_ACK,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 0,
		.rx_pid = PID_DATA1, .rx_data = { 0xDE, 0xAD, 0xBE, 0xEF }, .rx_len = 4,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 0,
		.check_toggle = true, .expected_toggle = true,
		.check_tx_len = true, .expected_tx_len = 0,
		.rx_pid = PID_ACK,
	});

	int_urb.dev = &udev;
	int_urb.pipe = cfhcd_make_pipe(PIPE_INTERRUPT, 1, 1, true);
	int_urb.transfer_buffer = int_buf;
	int_urb.transfer_buffer_length = 4;
	int_urb.interval = 256; /* 32 ms = 8 jiffies at HZ=250 */

	ctrl_urb.dev = &udev;
	ctrl_urb.pipe = cfhcd_make_pipe(PIPE_CONTROL, 1, 0, true);
	ctrl_urb.setup_packet = (unsigned char *)&setup;
	ctrl_urb.transfer_buffer = ctrl_buf;
	ctrl_urb.transfer_buffer_length = 4;

	start_jiffies = test_jiffies;
	CHECK(cfhcd_urb_enqueue(&hcd, &int_urb, 0) == 0);
	CHECK(cfhcd_urb_enqueue(&hcd, &ctrl_urb, 0) == 0);

	cfhcd_work(&c->work);

	/* Interrupt URB attempted once, yielded immediately with zero NAK sleep. */
	CHECK(sim.default_nak_count == 1);
	CHECK(sim.sleep_us_total == 0);
	/* Control URB completed immediately in the same worker pass. */
	CHECK(sim.giveback_count == 1);
	CHECK(sim.givebacks[0].urb == &ctrl_urb);
	CHECK(sim.givebacks[0].status == 0);
	CHECK(sim.givebacks[0].actual_length == 4);
	CHECK(memcmp(ctrl_buf, "\xDE\xAD\xBE\xEF", 4) == 0);
	/* Interrupt URB parked with int_timer armed for its interval. */
	CHECK(!list_empty(&c->urb_queue));
	CHECK(c->int_timer.active);
	CHECK(c->int_timer.expires == start_jiffies + 8);

	/* Cancellation of deferred interrupt URB succeeds immediately. */
	CHECK(cfhcd_urb_dequeue(&hcd, &int_urb, -ENOENT) == 0);
	CHECK(sim.giveback_count == 2);
	CHECK(sim.givebacks[1].urb == &int_urb);
	CHECK(sim.givebacks[1].status == -ENOENT);
	CHECK(list_empty(&c->urb_queue));

	/* B. Multi-packet interrupt URB preserves partial progress and toggle across NAK. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	memset(&udev, 0, sizeof(udev));
	udev.speed = USB_SPEED_HIGH;
	udev.maxpacket[0][2] = 64;

	{
		struct sim_pkt_resp p1 = {
			.expected_op = CMD_OP_IN, .expected_ep = 2,
			.rx_pid = PID_DATA0, .rx_len = 64,
		};
		struct sim_pkt_resp p2_nak = {
			.expected_op = CMD_OP_IN, .expected_ep = 2,
			.rx_pid = PID_NAK,
		};
		struct sim_pkt_resp p2_ok = {
			.expected_op = CMD_OP_IN, .expected_ep = 2,
			.rx_pid = PID_DATA1, .rx_len = 64,
		};

		memset(p1.rx_data, 0xA1, 64);
		memset(p2_ok.rx_data, 0xB2, 64);
		sim_push_resp(p1);
		sim_push_resp(p2_nak);
		sim_push_resp(p2_ok);
	}

	memset(&int_urb, 0, sizeof(int_urb));
	memset(int_buf, 0, sizeof(int_buf));
	int_urb.dev = &udev;
	int_urb.pipe = cfhcd_make_pipe(PIPE_INTERRUPT, 1, 2, true);
	int_urb.transfer_buffer = int_buf;
	int_urb.transfer_buffer_length = 128;
	int_urb.interval = 64; /* 8 ms = 2 jiffies */

	CHECK(cfhcd_urb_enqueue(&hcd, &int_urb, 0) == 0);
	cfhcd_work(&c->work);

	/* First 64B received, toggle flipped to DATA1, yielded on second packet's NAK. */
	CHECK(sim.giveback_count == 0);
	CHECK(int_urb.actual_length == 64);
	CHECK(usb_gettoggle(&udev, 2, 0) == true);
	CHECK(c->int_timer.active);

	/* Advance simulated time to next poll interval and fire int_timer. */
	test_jiffies = c->int_timer.expires;
	c->int_timer.func(&c->int_timer);
	cfhcd_work(&c->work);

	CHECK(sim.giveback_count == 1);
	CHECK(sim.givebacks[0].status == 0);
	CHECK(sim.givebacks[0].actual_length == 128);
	CHECK(int_buf[0] == 0xA1 && int_buf[63] == 0xA1);
	CHECK(int_buf[64] == 0xB2 && int_buf[127] == 0xB2);
	CHECK(usb_gettoggle(&udev, 2, 0) == false);

	/* C. Bulk NAK still uses bounded synchronous retry policy. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim.default_nak_ep_en = true;
	sim.default_nak_ep = 3;
	udev.maxpacket[0][3] = 64;

	{
		struct urb bulk_urb = {
			.dev = &udev,
			.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 3, true),
			.transfer_buffer = int_buf,
			.transfer_buffer_length = 8,
		};

		CHECK(cfhcd_run_bulk_int(c, &bulk_urb) == -ETIMEDOUT);
		CHECK(sim.sleep_us_total >= (unsigned long)CFHCD_NAK_TIMEOUT_MS * 1000UL);
	}
}

static void test_in_duplicate_toggle_discarded(void)
{
	struct usb_hcd hcd;
	struct device dev;
	struct workqueue_struct wq;
	struct cfhcd *c;
	struct usb_device udev = { .speed = USB_SPEED_HIGH };
	u8 buf[16];
	struct urb urb;

	/* A. DATA0, duplicate DATA0 (lost host ACK), then DATA1 -> each payload once. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	udev.maxpacket[0][1] = 8;

	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 1,
		.rx_pid = PID_DATA0, .rx_data = "ABCDEFGH", .rx_len = 8,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 1,
		.rx_pid = PID_DATA0, .rx_data = "XXXXXXXX", .rx_len = 8,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 1,
		.rx_pid = PID_DATA1, .rx_data = "12345678", .rx_len = 8,
	});

	memset(buf, 0, sizeof(buf));
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 1, true);
	urb.transfer_buffer = buf;
	urb.transfer_buffer_length = 16;

	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 3);
	CHECK(urb.actual_length == 16);
	CHECK(memcmp(buf, "ABCDEFGH12345678", 16) == 0);
	CHECK(usb_gettoggle(&udev, 1, 0) == false);

	/* B. Persistent mismatched DATA PID fails cleanly with -EPROTO. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	usb_settoggle(&udev, 1, 0, false);

	for (unsigned int i = 0; i < CFHCD_ERR_RETRIES + 1; i++) {
		sim_push_resp((struct sim_pkt_resp){
			.expected_op = CMD_OP_IN, .expected_ep = 1,
			.rx_pid = PID_DATA1, .rx_data = "BADBADBA", .rx_len = 8,
		});
	}

	memset(buf, 0, sizeof(buf));
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 1, true);
	urb.transfer_buffer = buf;
	urb.transfer_buffer_length = 16;

	CHECK(cfhcd_run_bulk_int(c, &urb) == -EPROTO);
	CHECK(sim.cmds_executed == CFHCD_ERR_RETRIES + 1);
	CHECK(urb.actual_length == 0);
	CHECK(usb_gettoggle(&udev, 1, 0) == false);

	/* C. Control STATUS IN rejects DATA0. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	udev.maxpacket[0][0] = 64;
	udev.maxpacket[1][0] = 64;
	{
		struct usb_ctrlrequest setup = {
			.bRequestType = USB_DIR_OUT,
			.bRequest = 0x05,
			.wLength = 0,
		};
		struct urb ctrl = {
			.dev = &udev,
			.pipe = cfhcd_make_pipe(PIPE_CONTROL, 1, 0, false),
			.setup_packet = (unsigned char *)&setup,
		};

		sim_push_resp((struct sim_pkt_resp){
			.expected_op = CMD_OP_SETUP, .expected_ep = 0, .rx_pid = PID_ACK,
		});
		sim_push_resp((struct sim_pkt_resp){
			.expected_op = CMD_OP_IN, .expected_ep = 0,
			.rx_pid = PID_DATA0, .rx_len = 0,
		});
		CHECK(cfhcd_run_control(c, &ctrl) == -EPROTO);
	}
}

static void test_zero_length_and_urb_zero_packet(void)
{
	struct usb_hcd hcd;
	struct device dev;
	struct workqueue_struct wq;
	struct cfhcd *c;
	struct usb_device udev = { .speed = USB_SPEED_HIGH };
	u8 buf[64];
	struct urb urb;

	udev.maxpacket[0][2] = 64;
	udev.maxpacket[1][2] = 64;

	/* A. Explicit zero-length bulk OUT without URB_ZERO_PACKET -> 1 ZLP, toggle flips. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	usb_settoggle(&udev, 2, 1, false);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = false,
		.check_tx_len = true, .expected_tx_len = 0,
		.rx_pid = PID_ACK,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, false);
	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 1);
	CHECK(usb_gettoggle(&udev, 2, 1) == true);

	/* B. Explicit zero-length bulk OUT with URB_ZERO_PACKET -> still 1 ZLP, not 2. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = true,
		.check_tx_len = true, .expected_tx_len = 0,
		.rx_pid = PID_ACK,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, false);
	urb.transfer_flags = URB_ZERO_PACKET;
	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 1);
	CHECK(usb_gettoggle(&udev, 2, 1) == false);

	/* C. Failed explicit zero-length bulk OUT does not advance toggle. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = false,
		.check_tx_len = true, .expected_tx_len = 0,
		.rx_pid = PID_STALL,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, false);
	CHECK(cfhcd_run_bulk_int(c, &urb) == -EPIPE);
	CHECK(sim.cmds_executed == 1);
	CHECK(usb_gettoggle(&udev, 2, 1) == false);

	/* D. Explicit zero-length bulk IN: valid ZLP succeeds, non-zero payload -> -EOVERFLOW. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	usb_settoggle(&udev, 2, 0, false);
	/* Duplicate DATA1 discarded before accepting matching DATA0 ZLP. */
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 2,
		.rx_pid = PID_DATA1, .rx_len = 0,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 2,
		.rx_pid = PID_DATA0, .rx_len = 0,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, true);
	urb.transfer_flags = URB_SHORT_NOT_OK;
	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 2);
	CHECK(urb.actual_length == 0);
	CHECK(usb_gettoggle(&udev, 2, 0) == true);

	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_IN, .expected_ep = 2,
		.rx_pid = PID_DATA1, .rx_data = "ABCD", .rx_len = 4,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, true);
	CHECK(cfhcd_run_bulk_int(c, &urb) == -EOVERFLOW);
	CHECK(sim.cmds_executed == 1);
	CHECK(urb.actual_length == 0);
	CHECK(usb_gettoggle(&udev, 2, 0) == false);

	/* E. Nonempty exact-multiple OUT with URB_ZERO_PACKET -> 2 packets (64B + ZLP). */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	usb_settoggle(&udev, 2, 1, false);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = false,
		.check_tx_len = true, .expected_tx_len = 64,
		.rx_pid = PID_ACK,
	});
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = true,
		.check_tx_len = true, .expected_tx_len = 0,
		.rx_pid = PID_ACK,
	});
	memset(buf, 0x5A, sizeof(buf));
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, false);
	urb.transfer_buffer = buf;
	urb.transfer_buffer_length = 64;
	urb.transfer_flags = URB_ZERO_PACKET;
	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 2);
	CHECK(urb.actual_length == 64);
	CHECK(usb_gettoggle(&udev, 2, 1) == false);

	/* F. Nonempty exact-multiple OUT without URB_ZERO_PACKET -> 1 packet (64B). */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	c = hcd_to_cfhcd(&hcd);
	sim_push_resp((struct sim_pkt_resp){
		.expected_op = CMD_OP_OUT, .expected_ep = 2,
		.check_toggle = true, .expected_toggle = false,
		.check_tx_len = true, .expected_tx_len = 64,
		.rx_pid = PID_ACK,
	});
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 2, false);
	urb.transfer_buffer = buf;
	urb.transfer_buffer_length = 64;
	CHECK(cfhcd_run_bulk_int(c, &urb) == 0);
	CHECK(sim.cmds_executed == 1);
	CHECK(urb.actual_length == 64);
	CHECK(usb_gettoggle(&udev, 2, 1) == true);

	/* G. Reject wMaxPacketSize > 64 with -EINVAL. */
	sim_reset();
	init_test_hcd(&hcd, &dev, &wq);
	udev.maxpacket[1][4] = 512;
	memset(&urb, 0, sizeof(urb));
	urb.dev = &udev;
	urb.pipe = cfhcd_make_pipe(PIPE_BULK, 1, 4, false);
	CHECK(cfhcd_urb_enqueue(&hcd, &urb, 0) == -EINVAL);
}

int main(void)
{
	test_auto_sof_command_admission();
	test_interrupt_nak_yields_to_control_and_preserves_progress();
	test_in_duplicate_toggle_discarded();
	test_zero_length_and_urb_zero_packet();
	printf("All caliptra_fpga_hcd regression tests passed.\n");
	return 0;
}
