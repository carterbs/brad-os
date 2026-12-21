import { z } from 'zod';

const barcodeType = z.enum(['code128', 'code39', 'qr']);
const valueSchema = z.string().min(1).max(200);
type BarcodePayload = { value?: string; barcode_type?: z.infer<typeof barcodeType> };

function validatePayload(data: BarcodePayload, context: z.RefinementCtx): void {
  if (data.value === undefined || data.barcode_type === undefined) return;
  const valid = data.barcode_type === 'code39'
    ? !/[^0-9A-Z .$/+%-]/.test(data.value)
    : !/[^\x00-\x7f]/.test(data.value) && (data.barcode_type !== 'qr' || !data.value.includes('\0'));
  if (!valid) {
    context.addIssue({ code: z.ZodIssueCode.custom, path: ['value'], message: 'Unsupported characters for barcode type' });
  }
}

export const createBarcodeSchema = z.object({
  label: z.string().min(1).max(100),
  value: valueSchema,
  barcode_type: barcodeType,
  color: z.string().regex(/^#[0-9A-Fa-f]{6}$/, 'Must be a hex color like #FF00FF'),
  sort_order: z.number().int().nonnegative().default(0),
}).superRefine(validatePayload);

export const updateBarcodeSchema = z.object({
  label: z.string().min(1).max(100).optional(),
  value: valueSchema.optional(),
  barcode_type: barcodeType.optional(),
  color: z.string().regex(/^#[0-9A-Fa-f]{6}$/).optional(),
  sort_order: z.number().int().nonnegative().optional(),
}).superRefine(validatePayload);

export type CreateBarcodeInput = z.infer<typeof createBarcodeSchema>;
export type UpdateBarcodeInput = z.infer<typeof updateBarcodeSchema>;

// DTO aliases (canonical — replaces manual interfaces in types/database.ts)
export type CreateBarcodeDTO = CreateBarcodeInput;
export type UpdateBarcodeDTO = UpdateBarcodeInput;
