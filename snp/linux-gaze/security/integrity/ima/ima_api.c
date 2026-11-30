// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (C) 2008 IBM Corporation
 *
 * Author: Mimi Zohar <zohar@us.ibm.com>
 *
 * File: ima_api.c
 *	Implements must_appraise_or_measure, collect_measurement,
 *	appraise_measurement, store_measurement and store_template.
 */
#include <linux/slab.h>
#include <linux/bitmap.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/xattr.h>
#include <linux/evm.h>
#include <linux/fsverity.h>
#include <linux/namei.h>
#include <linux/overflow.h>
#include <uapi/linux/xattr.h>

#include "ima.h"

/*
 * ima_free_template_entry - free an existing template entry
 */
void ima_free_template_entry(struct ima_template_entry *entry)
{
	int i;

	for (i = 0; i < entry->template_desc->num_fields; i++)
		kfree(entry->template_data[i].data);

	kfree(entry->digests);
	kfree(entry);
}

/*
 * ima_alloc_init_template - create and initialize a new template entry
 */
int ima_alloc_init_template(struct ima_event_data *event_data,
			    struct ima_template_entry **entry,
			    struct ima_template_desc *desc)
{
	struct ima_template_desc *template_desc;
	struct tpm_digest *digests;
	int i, result = 0;

	if (desc)
		template_desc = desc;
	else
		template_desc = ima_template_desc_current();

	*entry = kzalloc(struct_size(*entry, template_data,
				     template_desc->num_fields), GFP_NOFS);
	if (!*entry)
		return -ENOMEM;

	digests = kcalloc(NR_BANKS(ima_tpm_chip) + ima_extra_slots,
			  sizeof(*digests), GFP_NOFS);
	if (!digests) {
		kfree(*entry);
		*entry = NULL;
		return -ENOMEM;
	}

	(*entry)->digests = digests;
	(*entry)->template_desc = template_desc;
	for (i = 0; i < template_desc->num_fields; i++) {
		const struct ima_template_field *field =
			template_desc->fields[i];
		u32 len;

		result = field->field_init(event_data,
					   &((*entry)->template_data[i]));
		if (result != 0)
			goto out;

		len = (*entry)->template_data[i].len;
		(*entry)->template_data_len += sizeof(len);
		(*entry)->template_data_len += len;
	}
	return 0;
out:
	ima_free_template_entry(*entry);
	*entry = NULL;
	return result;
}

/*
 * ima_store_template - store ima template measurements
 *
 * Calculate the hash of a template entry, add the template entry
 * to an ordered list of measurement entries maintained inside the kernel,
 * and also update the aggregate integrity value (maintained inside the
 * configured TPM PCR) over the hashes of the current list of measurement
 * entries.
 *
 * Applications retrieve the current kernel-held measurement list through
 * the securityfs entries in /sys/kernel/security/ima. The signed aggregate
 * TPM PCR (called quote) can be retrieved using a TPM user space library
 * and is used to validate the measurement list.
 *
 * Returns 0 on success, error code otherwise
 */
int ima_store_template(struct ima_template_entry *entry,
		       int violation, struct inode *inode,
		       const unsigned char *filename, int pcr)
{
	static const char op[] = "add_template_measure";
	static const char audit_cause[] = "hashing_error";
	char *template_name = entry->template_desc->name;
	int result;

	if (!violation) {
		result = ima_calc_field_array_hash(&entry->template_data[0],
						   entry);
		if (result < 0) {
			integrity_audit_msg(AUDIT_INTEGRITY_PCR, inode,
					    template_name, op,
					    audit_cause, result, 0);
			return result;
		}
	}
	entry->pcr = pcr;
	result = ima_add_template_entry(entry, violation, op, inode, filename);
	return result;
}

/*
 * ima_add_violation - add violation to measurement list.
 *
 * Violations are flagged in the measurement list with zero hash values.
 * By extending the PCR with 0xFF's instead of with zeroes, the PCR
 * value is invalidated.
 */
void ima_add_violation(struct file *file, const unsigned char *filename,
		       struct ima_iint_cache *iint, const char *op,
		       const char *cause)
{
	struct ima_template_entry *entry;
	struct inode *inode = file_inode(file);
	struct ima_event_data event_data = { .iint = iint,
					     .file = file,
					     .filename = filename,
					     .violation = cause };
	int violation = 1;
	int result;

	/* can overflow, only indicator */
	atomic_long_inc(&ima_htable.violations);

	result = ima_alloc_init_template(&event_data, &entry, NULL);
	if (result < 0) {
		result = -ENOMEM;
		goto err_out;
	}
	result = ima_store_template(entry, violation, inode,
				    filename, CONFIG_IMA_MEASURE_PCR_IDX);
	if (result < 0)
		ima_free_template_entry(entry);
err_out:
	integrity_audit_msg(AUDIT_INTEGRITY_PCR, inode, filename,
			    op, cause, result, 0);
}

/**
 * ima_get_action - appraise & measure decision based on policy.
 * @idmap: idmap of the mount the inode was found from
 * @inode: pointer to the inode associated with the object being validated
 * @cred: pointer to credentials structure to validate
 * @secid: secid of the task being validated
 * @mask: contains the permission mask (MAY_READ, MAY_WRITE, MAY_EXEC,
 *        MAY_APPEND)
 * @func: caller identifier
 * @pcr: pointer filled in if matched measure policy sets pcr=
 * @template_desc: pointer filled in if matched measure policy sets template=
 * @func_data: func specific data, may be NULL
 * @allowed_algos: allowlist of hash algorithms for the IMA xattr
 *
 * The policy is defined in terms of keypairs:
 *		subj=, obj=, type=, func=, mask=, fsmagic=
 *	subj,obj, and type: are LSM specific.
 *	func: FILE_CHECK | BPRM_CHECK | CREDS_CHECK | MMAP_CHECK | MODULE_CHECK
 *	| KEXEC_CMDLINE | KEY_CHECK | CRITICAL_DATA | SETXATTR_CHECK
 *	| MMAP_CHECK_REQPROT
 *	mask: contains the permission mask
 *	fsmagic: hex value
 *
 * Returns IMA_MEASURE, IMA_APPRAISE mask.
 *
 */
int ima_get_action(struct mnt_idmap *idmap, struct inode *inode,
		   const struct cred *cred, u32 secid, int mask,
		   enum ima_hooks func, int *pcr,
		   struct ima_template_desc **template_desc,
		   const char *func_data, unsigned int *allowed_algos)
{
	int flags = IMA_MEASURE | IMA_AUDIT | IMA_APPRAISE | IMA_HASH;

	flags &= ima_policy_flag;

	return ima_match_policy(idmap, inode, cred, secid, func, mask,
				flags, pcr, template_desc, func_data,
				allowed_algos);
}

static bool ima_get_verity_digest(struct ima_iint_cache *iint,
				  struct inode *inode,
				  struct ima_max_digest_data *hash)
{
	enum hash_algo alg;
	int digest_len;

	/*
	 * On failure, 'measure' policy rules will result in a file data
	 * hash containing 0's.
	 */
	digest_len = fsverity_get_digest(inode, hash->digest, NULL, &alg);
	if (digest_len == 0)
		return false;

	/*
	 * Unlike in the case of actually calculating the file hash, in
	 * the fsverity case regardless of the hash algorithm, return
	 * the verity digest to be included in the measurement list. A
	 * mismatch between the verity algorithm and the xattr signature
	 * algorithm, if one exists, will be detected later.
	 */
	hash->hdr.algo = alg;
	hash->hdr.length = digest_len;
	return true;
}

void ima_free_lazy_data(struct ima_lazy_data *lazy)
{
	unsigned long i;

	if (!lazy)
		return;
	if (!refcount_dec_and_test(&lazy->refs))
		return;
	if (lazy->metadata_pages) {
		for (i = 0; i < lazy->nr_metadata_pages; i++)
			kfree(lazy->metadata_pages[i]);
	}
	if (lazy->writable_mappings_denied)
		mapping_allow_writable(lazy->deny_write_inode->i_mapping);
	if (lazy->deny_write_inode) {
		atomic_inc(&lazy->deny_write_inode->i_writecount);
	}
	bitmap_free(lazy->failed_metadata_pages);
	bitmap_free(lazy->loading_metadata_pages);
	kvfree(lazy->metadata_pages);
	kvfree(lazy->metadata_hashes);
	bitmap_free(lazy->failed_blocks);
	bitmap_free(lazy->verifying_blocks);
	bitmap_free(lazy->verified_blocks);
	kvfree(lazy->block_hashes);
	kfree(lazy);
}

/*
 * ima_open_lazy_companion - open the companion file holding lazy block hashes
 *
 * The companion file is named ".ima.lazy.<filename>" in the same directory as
 * the original file. It contains raw per-block hash digests concatenated.
 */
struct file *ima_open_lazy_companion(struct file *orig_file)
{
	struct dentry *dentry = file_dentry(orig_file);
	struct dentry *parent = dentry->d_parent;
	struct dentry *comp_dentry;
	struct path comp_path;
	struct file *comp_file;
	char comp_name[NAME_MAX];
	int len;

	len = snprintf(comp_name, sizeof(comp_name), "%s%s",
		       IMA_LAZY_COMPANION_PREFIX, dentry->d_name.name);
	if (len >= sizeof(comp_name))
		return ERR_PTR(-ENAMETOOLONG);

	comp_dentry = lookup_one_len_unlocked(comp_name, parent, len);
	if (IS_ERR(comp_dentry))
		return ERR_CAST(comp_dentry);

	if (!d_is_reg(comp_dentry)) {
		dput(comp_dentry);
		return ERR_PTR(-ENOENT);
	}

	comp_path.dentry = comp_dentry;
	comp_path.mnt = mntget(orig_file->f_path.mnt);

	comp_file = dentry_open(&comp_path, O_RDONLY, orig_file->f_cred);

	path_put(&comp_path);
	return comp_file;
}

/*
 * ima_read_lazy_xattr - read and verify lazy block hash metadata
 *
 * v1/v2 read and authenticate the complete flat digest array.  v3 only reads
 * and authenticates the compact metadata-page index. Individual metadata
 * pages are authenticated on demand through short-lived companion opens.
 *
 * @orig_file: the file being measured (needed to locate companion file)
 * @lazy_out:  on success, receives the populated ima_lazy_data
 *
 * Return 0 on success, negative error otherwise.
 */
int ima_read_lazy_xattr(struct file *orig_file, struct ima_lazy_data **lazy_out)
{
	struct dentry *dentry = file_dentry(orig_file);
	struct ima_lazy_xattr_hdr *hdr = NULL;
	struct ima_lazy_data *lazy = NULL;
	struct ima_lazy_companion_hdr_v3 comp_hdr;
	struct ima_max_digest_data verify_hash;
	struct ima_digest_data *vhdr = container_of(&verify_hash.hdr,
					struct ima_digest_data, hdr);
	struct file *comp_file = NULL;
	void *prefix = NULL;
	const u8 *xattr_root;
	int ret, hash_len;
	ssize_t bytes_read;
	unsigned long nr_pages;
	unsigned long nr_blocks;
	unsigned long file_pages;
	unsigned int block_pages = 1;
	size_t expected_xattr;
	size_t hashes_size = 0;
	loff_t comp_size;

	*lazy_out = NULL;

	/*
	 * Lazy data is verified by ext4 immediately before cached contents
	 * are exposed. Other filesystems and DAX bypass those entry points.
	 */
	if (strcmp(dentry->d_sb->s_type->name, "ext4") ||
	    IS_DAX(file_inode(orig_file)))
		return -EOPNOTSUPP;

	/* 1. Read the small xattr header */
	ret = vfs_getxattr_alloc(&nop_mnt_idmap, dentry, XATTR_NAME_IMA_LAZY,
				 (char **)&hdr, 0, GFP_NOFS);
	if (ret <= 0)
		return ret == 0 ? -ENODATA : ret;

	if (ret < sizeof(*hdr) || hdr->algo >= HASH_ALGO__LAST) {
		ret = -EINVAL;
		goto out_free_hdr;
	}

	nr_pages = le32_to_cpu(hdr->nr_pages);
	hash_len = hash_digest_size[hdr->algo];
	if (hash_len <= 0 || hash_len > HASH_MAX_DIGESTSIZE) {
		ret = -EINVAL;
		goto out_free_hdr;
	}
	if (hdr->version == IMA_LAZY_XATTR_VERSION_V1) {
		expected_xattr = sizeof(*hdr) + hash_len;
		xattr_root = hdr->root_hash;
	} else if (hdr->version == IMA_LAZY_XATTR_VERSION_V2 ||
		   hdr->version == IMA_LAZY_XATTR_VERSION) {
		struct ima_lazy_xattr_hdr_v2 *hdr_v2 =
			(struct ima_lazy_xattr_hdr_v2 *)hdr;

		if (ret < sizeof(*hdr_v2)) {
			ret = -EINVAL;
			goto out_free_hdr;
		}

		block_pages = le32_to_cpu(hdr_v2->block_pages);
		expected_xattr = sizeof(*hdr_v2) + hash_len;
		xattr_root = hdr_v2->root_hash;
	} else {
		ret = -EINVAL;
		goto out_free_hdr;
	}

	if (ret < expected_xattr || nr_pages == 0 || block_pages == 0 ||
	    block_pages > IMA_LAZY_MAX_BLOCK_PAGES ||
	    !is_power_of_2(block_pages) ||
	    (hdr->version == IMA_LAZY_XATTR_VERSION &&
	     ret != expected_xattr)) {
		ret = -EINVAL;
		goto out_free_hdr;
	}
	file_pages = max_t(unsigned long, 1,
			   DIV_ROUND_UP(i_size_read(file_inode(orig_file)),
					PAGE_SIZE));
	if (nr_pages != file_pages) {
		ret = -EINVAL;
		goto out_free_hdr;
	}
	nr_blocks = DIV_ROUND_UP(nr_pages, block_pages);

	/* 2. Open the companion file with per-block hashes */
	comp_file = ima_open_lazy_companion(orig_file);
	if (IS_ERR(comp_file)) {
		ret = PTR_ERR(comp_file);
		comp_file = NULL;
		goto out_free_hdr;
	}

	comp_size = i_size_read(file_inode(comp_file));

	/* 3. Allocate and populate ima_lazy_data */
	lazy = kzalloc(sizeof(*lazy) + hash_len, GFP_NOFS);
	if (!lazy) {
		ret = -ENOMEM;
		goto out_close_comp;
	}
	refcount_set(&lazy->refs, 1);
	ret = deny_write_access(orig_file);
	if (ret)
		goto out_free_pages;
	lazy->deny_write_inode = file_inode(orig_file);
	ret = mapping_deny_writable(orig_file->f_mapping);
	if (ret)
		goto out_free_pages;
	lazy->writable_mappings_denied = true;

	lazy->version = hdr->version;
	lazy->algo = hdr->algo;
	lazy->hash_length = hash_len;
	lazy->nr_pages = nr_pages;
	lazy->block_pages = block_pages;
	lazy->nr_blocks = nr_blocks;
	memcpy(lazy->root_hash, xattr_root, hash_len);
	lazy->verified_blocks = bitmap_zalloc(nr_blocks, GFP_NOFS);
	lazy->verifying_blocks = bitmap_zalloc(nr_blocks, GFP_NOFS);
	lazy->failed_blocks = bitmap_zalloc(nr_blocks, GFP_NOFS);
	if (!lazy->verified_blocks || !lazy->verifying_blocks ||
	    !lazy->failed_blocks) {
		ret = -ENOMEM;
		goto out_free_pages;
	}
	init_waitqueue_head(&lazy->verify_wait);

	if (hdr->version != IMA_LAZY_XATTR_VERSION) {
		if (check_mul_overflow((size_t)nr_blocks, (size_t)hash_len,
				       &hashes_size) ||
		    comp_size < 0 || (u64)comp_size < hashes_size) {
			ret = -EINVAL;
			goto out_free_pages;
		}
		lazy->block_hashes = kvmalloc(hashes_size, GFP_NOFS);
		if (!lazy->block_hashes) {
			ret = -ENOMEM;
			goto out_free_pages;
		}

		bytes_read = integrity_kernel_read(comp_file, 0,
						   lazy->block_hashes,
						   hashes_size);
		if (bytes_read != hashes_size) {
			ret = bytes_read < 0 ? bytes_read : -EIO;
			goto out_free_pages;
		}

		vhdr->algo = lazy->algo;
		vhdr->length = hash_len;
		ret = ima_calc_buffer_hash(lazy->block_hashes,
					   (loff_t)hashes_size, vhdr);
		if (ret)
			goto out_free_pages;
	} else {
		u64 data_hashes_offset;
		u64 expected_comp_size;
		size_t index_size;
		size_t unaligned_prefix_size;
		size_t prefix_size;
		unsigned int hashes_per_page;
		unsigned long nr_metadata_pages;

		bytes_read = integrity_kernel_read(comp_file, 0, &comp_hdr,
						   sizeof(comp_hdr));
		if (bytes_read != sizeof(comp_hdr)) {
			ret = bytes_read < 0 ? bytes_read : -EIO;
			goto out_free_pages;
		}

		hashes_per_page = IMA_LAZY_METADATA_PAGE_SIZE / hash_len;
		nr_metadata_pages = DIV_ROUND_UP(nr_blocks, hashes_per_page);
		if (memcmp(comp_hdr.magic, IMA_LAZY_V3_MAGIC,
			   IMA_LAZY_V3_MAGIC_SIZE) ||
		    comp_hdr.version != IMA_LAZY_XATTR_VERSION ||
		    comp_hdr.algo != lazy->algo ||
		    le16_to_cpu(comp_hdr.header_size) != sizeof(comp_hdr) ||
		    le32_to_cpu(comp_hdr.nr_pages) != nr_pages ||
		    le32_to_cpu(comp_hdr.block_pages) != block_pages ||
		    le32_to_cpu(comp_hdr.nr_blocks) != nr_blocks ||
		    le32_to_cpu(comp_hdr.metadata_page_size) !=
				IMA_LAZY_METADATA_PAGE_SIZE ||
		    le32_to_cpu(comp_hdr.hashes_per_metadata_page) !=
				hashes_per_page ||
		    le32_to_cpu(comp_hdr.nr_metadata_pages) !=
				nr_metadata_pages ||
		    le32_to_cpu(comp_hdr.metadata_hashes_offset) !=
				sizeof(comp_hdr) ||
		    comp_hdr.reserved[0] || comp_hdr.reserved[1]) {
			ret = -EINVAL;
			goto out_free_pages;
		}

		if (check_mul_overflow((size_t)nr_metadata_pages,
				       (size_t)hash_len, &index_size) ||
		    check_add_overflow(sizeof(comp_hdr), index_size,
				       &unaligned_prefix_size)) {
			ret = -EOVERFLOW;
			goto out_free_pages;
		}
		prefix_size = ALIGN(unaligned_prefix_size,
				    IMA_LAZY_METADATA_PAGE_SIZE);
		if (prefix_size < unaligned_prefix_size ||
		    check_mul_overflow((u64)nr_metadata_pages,
				       (u64)IMA_LAZY_METADATA_PAGE_SIZE,
				       &expected_comp_size) ||
		    check_add_overflow((u64)prefix_size, expected_comp_size,
				       &expected_comp_size)) {
			ret = -EOVERFLOW;
			goto out_free_pages;
		}

		data_hashes_offset =
			le64_to_cpu(comp_hdr.data_hashes_offset);
		if (data_hashes_offset != prefix_size ||
		    le64_to_cpu(comp_hdr.companion_size) !=
				expected_comp_size ||
		    comp_size < 0 || (u64)comp_size != expected_comp_size) {
			ret = -EINVAL;
			goto out_free_pages;
		}

		prefix = kvmalloc(prefix_size, GFP_NOFS);
		if (!prefix) {
			ret = -ENOMEM;
			goto out_free_pages;
		}
		bytes_read = integrity_kernel_read(comp_file, 0, prefix,
						   prefix_size);
		if (bytes_read != prefix_size) {
			ret = bytes_read < 0 ? bytes_read : -EIO;
			goto out_free_pages;
		}
		ima_lazy_count_metadata_index(prefix_size);
		if (memcmp(prefix, &comp_hdr, sizeof(comp_hdr)) ||
		    memchr_inv((u8 *)prefix + unaligned_prefix_size, 0,
			       prefix_size - unaligned_prefix_size)) {
			ret = -EINVAL;
			goto out_free_pages;
		}

		vhdr->algo = lazy->algo;
		vhdr->length = hash_len;
		ret = ima_calc_buffer_hash(prefix, (loff_t)prefix_size, vhdr);
		if (ret)
			goto out_free_pages;

		lazy->metadata_hashes = kvmalloc(index_size, GFP_NOFS);
		lazy->metadata_pages =
			kvcalloc(nr_metadata_pages,
				 sizeof(*lazy->metadata_pages), GFP_NOFS);
		lazy->loading_metadata_pages =
			bitmap_zalloc(nr_metadata_pages, GFP_NOFS);
		lazy->failed_metadata_pages =
			bitmap_zalloc(nr_metadata_pages, GFP_NOFS);
		if (!lazy->metadata_hashes || !lazy->metadata_pages ||
		    !lazy->loading_metadata_pages ||
		    !lazy->failed_metadata_pages) {
			ret = -ENOMEM;
			goto out_free_pages;
		}
		memcpy(lazy->metadata_hashes,
		       (u8 *)prefix + sizeof(comp_hdr), index_size);
		lazy->hashes_per_metadata_page = hashes_per_page;
		lazy->nr_metadata_pages = nr_metadata_pages;
		lazy->data_hashes_offset = data_hashes_offset;
		init_waitqueue_head(&lazy->metadata_wait);
	}

	if (memcmp(vhdr->digest, lazy->root_hash, hash_len) != 0) {
		pr_err("IMA: lazy root hash verification failed for %s\n",
		       dentry->d_name.name);
		ret = -EINVAL;
		goto out_free_pages;
	}

	kvfree(prefix);
	if (comp_file)
		fput(comp_file);
	kfree(hdr);
	*lazy_out = lazy;
	return 0;

out_free_pages:
	kvfree(prefix);
	ima_free_lazy_data(lazy);
	lazy = NULL;
out_close_comp:
	if (comp_file && !IS_ERR(comp_file))
		fput(comp_file);
out_free_hdr:
	kfree(hdr);
	return ret;
}

/*
 * ima_collect_measurement - collect file measurement
 *
 * Calculate the file hash, if it doesn't already exist,
 * storing the measurement and i_version in the iint.
 *
 * Must be called with iint->mutex held.
 *
 * Return 0 on success, error code otherwise
 */
int ima_collect_measurement(struct ima_iint_cache *iint, struct file *file,
			    void *buf, loff_t size, enum hash_algo algo,
			    struct modsig *modsig)
{
	const char *audit_cause = "failed";
	struct inode *inode = file_inode(file);
	struct inode *real_inode = d_real_inode(file_dentry(file));
	struct ima_max_digest_data hash;
	struct ima_digest_data *hash_hdr = container_of(&hash.hdr,
						struct ima_digest_data, hdr);
	struct name_snapshot filename;
	struct kstat stat;
	int result = 0;
	int length;
	void *tmpbuf;
	u64 i_version = 0;

	/*
	 * Always collect the modsig, because IMA might have already collected
	 * the file digest without collecting the modsig in a previous
	 * measurement rule.
	 */
	if (modsig)
		ima_collect_modsig(modsig, buf, size);

	if (iint->flags & IMA_COLLECTED)
		goto out;

	/*
	 * Detecting file change is based on i_version. On filesystems
	 * which do not support i_version, support was originally limited
	 * to an initial measurement/appraisal/audit, but was modified to
	 * assume the file changed.
	 */
	result = vfs_getattr_nosec(&file->f_path, &stat, STATX_CHANGE_COOKIE,
				   AT_STATX_SYNC_AS_STAT);
	if (!result && (stat.result_mask & STATX_CHANGE_COOKIE))
		i_version = stat.change_cookie;
	hash.hdr.algo = algo;
	hash.hdr.length = hash_digest_size[algo];

	/* Initialize hash digest to 0's in case of failure */
	memset(&hash.digest, 0, sizeof(hash.digest));

	if (iint->flags & IMA_VERITY_REQUIRED) {
		if (!ima_get_verity_digest(iint, inode, &hash)) {
			audit_cause = "no-verity-digest";
			result = -ENODATA;
		}
	} else if (buf) {
		result = ima_calc_buffer_hash(buf, size, hash_hdr);
	} else {
		struct ima_lazy_data *lazy = NULL;

		if (!test_bit(IMA_LAZY_INVALID, &iint->atomic_flags))
			result = ima_read_lazy_xattr(file, &lazy);

		if (result == 0 && lazy) {
			hash.hdr.algo = lazy->algo;
			hash.hdr.length = lazy->hash_length;
			memcpy(hash.digest, lazy->root_hash,
			       lazy->hash_length);
			ima_set_lazy_data(iint, lazy);
			ima_enable_lazy_verification();
		}

		if (result || !lazy) {
			ima_free_lazy_data(lazy);
			set_bit(IMA_LAZY_INVALID, &iint->atomic_flags);
			result = ima_calc_file_hash(file, hash_hdr);
		}
	}

	if (result && result != -EBADF && result != -EINVAL)
		goto out;

	length = sizeof(hash.hdr) + hash.hdr.length;
	tmpbuf = krealloc(iint->ima_hash, length, GFP_NOFS);
	if (!tmpbuf) {
		result = -ENOMEM;
		goto out;
	}

	iint->ima_hash = tmpbuf;
	memcpy(iint->ima_hash, &hash, length);
	if (real_inode == inode)
		iint->real_inode.version = i_version;
	else
		integrity_inode_attrs_store(&iint->real_inode, i_version,
					    real_inode);

	/* Possibly temporary failure due to type of read (eg. O_DIRECT) */
	if (!result)
		iint->flags |= IMA_COLLECTED;
out:
	if (result) {
		if (file->f_flags & O_DIRECT)
			audit_cause = "failed(directio)";

		take_dentry_name_snapshot(&filename, file->f_path.dentry);

		integrity_audit_msg(AUDIT_INTEGRITY_DATA, inode,
				    filename.name.name, "collect_data",
				    audit_cause, result, 0);

		release_dentry_name_snapshot(&filename);
	}
	return result;
}

/*
 * ima_store_measurement - store file measurement
 *
 * Create an "ima" template and then store the template by calling
 * ima_store_template.
 *
 * We only get here if the inode has not already been measured,
 * but the measurement could already exist:
 *	- multiple copies of the same file on either the same or
 *	  different filesystems.
 *	- the inode was previously flushed as well as the iint info,
 *	  containing the hashing info.
 *
 * Must be called with iint->mutex held.
 */
void ima_store_measurement(struct ima_iint_cache *iint, struct file *file,
			   const unsigned char *filename,
			   struct evm_ima_xattr_data *xattr_value,
			   int xattr_len, const struct modsig *modsig, int pcr,
			   struct ima_template_desc *template_desc)
{
	static const char op[] = "add_template_measure";
	static const char audit_cause[] = "ENOMEM";
	int result = -ENOMEM;
	struct inode *inode = file_inode(file);
	struct ima_template_entry *entry;
	struct ima_event_data event_data = { .iint = iint,
					     .file = file,
					     .filename = filename,
					     .xattr_value = xattr_value,
					     .xattr_len = xattr_len,
					     .modsig = modsig };
	int violation = 0;

	/*
	 * We still need to store the measurement in the case of MODSIG because
	 * we only have its contents to put in the list at the time of
	 * appraisal, but a file measurement from earlier might already exist in
	 * the measurement list.
	 */
	if (iint->measured_pcrs & (0x1 << pcr) && !modsig)
		return;

	result = ima_alloc_init_template(&event_data, &entry, template_desc);
	if (result < 0) {
		integrity_audit_msg(AUDIT_INTEGRITY_PCR, inode, filename,
				    op, audit_cause, result, 0);
		return;
	}

	result = ima_store_template(entry, violation, inode, filename, pcr);
	if ((!result || result == -EEXIST) && !(file->f_flags & O_DIRECT)) {
		iint->flags |= IMA_MEASURED;
		iint->measured_pcrs |= (0x1 << pcr);
	}
	if (result < 0)
		ima_free_template_entry(entry);
}

void ima_audit_measurement(struct ima_iint_cache *iint,
			   const unsigned char *filename)
{
	struct audit_buffer *ab;
	char *hash;
	const char *algo_name = hash_algo_name[iint->ima_hash->algo];
	int i;

	if (iint->flags & IMA_AUDITED)
		return;

	hash = kzalloc((iint->ima_hash->length * 2) + 1, GFP_KERNEL);
	if (!hash)
		return;

	for (i = 0; i < iint->ima_hash->length; i++)
		hex_byte_pack(hash + (i * 2), iint->ima_hash->digest[i]);
	hash[i * 2] = '\0';

	ab = audit_log_start(audit_context(), GFP_KERNEL,
			     AUDIT_INTEGRITY_RULE);
	if (!ab)
		goto out;

	audit_log_format(ab, "file=");
	audit_log_untrustedstring(ab, filename);
	audit_log_format(ab, " hash=\"%s:%s\"", algo_name, hash);

	audit_log_task_info(ab);
	audit_log_end(ab);

	iint->flags |= IMA_AUDITED;
out:
	kfree(hash);
	return;
}

/*
 * ima_d_path - return a pointer to the full pathname
 *
 * Attempt to return a pointer to the full pathname for use in the
 * IMA measurement list, IMA audit records, and auditing logs.
 *
 * On failure, return a pointer to a copy of the filename, not dname.
 * Returning a pointer to dname, could result in using the pointer
 * after the memory has been freed.
 */
const char *ima_d_path(const struct path *path, char **pathbuf, char *namebuf)
{
	struct name_snapshot filename;
	char *pathname = NULL;

	*pathbuf = __getname();
	if (*pathbuf) {
		pathname = d_absolute_path(path, *pathbuf, PATH_MAX);
		if (IS_ERR(pathname)) {
			__putname(*pathbuf);
			*pathbuf = NULL;
			pathname = NULL;
		}
	}

	if (!pathname) {
		take_dentry_name_snapshot(&filename, path->dentry);
		strscpy(namebuf, filename.name.name, NAME_MAX);
		release_dentry_name_snapshot(&filename);

		pathname = namebuf;
	}

	return pathname;
}
