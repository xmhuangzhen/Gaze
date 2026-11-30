/* SPDX-License-Identifier: GPL-2.0 */
#undef TRACE_SYSTEM
#define TRACE_SYSTEM ima

#if !defined(_TRACE_IMA_H) || defined(TRACE_HEADER_MULTI_READ)
#define _TRACE_IMA_H

#include <linux/kdev_t.h>
#include <linux/tracepoint.h>
#include <linux/types.h>

TRACE_EVENT(ima_lazy_verify,

	TP_PROTO(dev_t dev, unsigned long ino, const char *filename,
		 unsigned long block_idx, loff_t block_offset, size_t block_len,
		 u64 latency_ns, int rc),

	TP_ARGS(dev, ino, filename, block_idx, block_offset, block_len,
		latency_ns, rc),

	TP_STRUCT__entry(
		__field(dev_t, dev)
		__field(unsigned long, ino)
		__string(filename, filename)
		__field(unsigned long, block_idx)
		__field(loff_t, block_offset)
		__field(size_t, block_len)
		__field(u64, latency_ns)
		__field(int, rc)
		__field(bool, first_touch)
	),

	TP_fast_assign(
		__entry->dev = dev;
		__entry->ino = ino;
		__assign_str(filename);
		__entry->block_idx = block_idx;
		__entry->block_offset = block_offset;
		__entry->block_len = block_len;
		__entry->latency_ns = latency_ns;
		__entry->rc = rc;
		__entry->first_touch = true;
	),

	TP_printk("dev=%d:%d ino=%lu name=%s block=%lu offset=%lld len=%zu latency_ns=%llu rc=%d first_touch=%d",
		  MAJOR(__entry->dev), MINOR(__entry->dev), __entry->ino,
		  __get_str(filename), __entry->block_idx,
		  __entry->block_offset, __entry->block_len,
		  (unsigned long long)__entry->latency_ns, __entry->rc,
		  __entry->first_touch)
);

TRACE_EVENT(ima_lazy_metadata_verify,

	TP_PROTO(dev_t dev, unsigned long ino, unsigned long metadata_page_idx,
		 size_t bytes_read, u64 latency_ns, int rc),

	TP_ARGS(dev, ino, metadata_page_idx, bytes_read, latency_ns, rc),

	TP_STRUCT__entry(
		__field(dev_t, dev)
		__field(unsigned long, ino)
		__field(unsigned long, metadata_page_idx)
		__field(size_t, bytes_read)
		__field(u64, latency_ns)
		__field(int, rc)
	),

	TP_fast_assign(
		__entry->dev = dev;
		__entry->ino = ino;
		__entry->metadata_page_idx = metadata_page_idx;
		__entry->bytes_read = bytes_read;
		__entry->latency_ns = latency_ns;
		__entry->rc = rc;
	),

	TP_printk("dev=%d:%d ino=%lu metadata_page=%lu bytes=%zu latency_ns=%llu rc=%d",
		  MAJOR(__entry->dev), MINOR(__entry->dev), __entry->ino,
		  __entry->metadata_page_idx, __entry->bytes_read,
		  (unsigned long long)__entry->latency_ns, __entry->rc)
);

#endif /* _TRACE_IMA_H */

/* This part must be outside protection. */
#include <trace/define_trace.h>
