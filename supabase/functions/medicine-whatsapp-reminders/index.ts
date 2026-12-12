import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

type HealthRecord = {
  id: string;
  farm_id: string;
  goat_id: string;
  record_type: string;
  item_name: string;
  dose: string | null;
  next_due_date: string;
};

type ReminderSetting = {
  farm_id: string;
  recipient_phone: string;
};

const supabaseUrl = Deno.env.get("SUPABASE_URL");
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
const cronSecret = Deno.env.get("MEDICINE_REMINDER_CRON_SECRET");
const phoneNumberId = Deno.env.get("WHATSAPP_PHONE_NUMBER_ID");
const accessToken = Deno.env.get("WHATSAPP_ACCESS_TOKEN");
const templateName = Deno.env.get("WHATSAPP_TEMPLATE_NAME");
const templateLanguage = Deno.env.get("WHATSAPP_TEMPLATE_LANGUAGE");
const graphApiVersion = Deno.env.get("WHATSAPP_GRAPH_API_VERSION");

function localDateInIndia(date: Date): string {
  return new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Kolkata",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).format(date);
}

function addDays(date: string, days: number): string {
  const [year, month, day] = date.split("-").map(Number);
  const value = new Date(Date.UTC(year, month - 1, day + days));
  return value.toISOString().slice(0, 10);
}

function dateForTemplate(date: string): string {
  const [year, month, day] = date.split("-");
  return `${day}-${month}-${year}`;
}

async function sendWhatsAppMessage(
  recipient: string,
  record: HealthRecord,
  offsetDays: number,
): Promise<string> {
  const response = await fetch(
    `https://graph.facebook.com/${graphApiVersion}/${phoneNumberId}/messages`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${accessToken}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        messaging_product: "whatsapp",
        to: recipient.replace(/^\+/, ""),
        type: "template",
        template: {
          name: templateName,
          language: { code: templateLanguage },
          components: [{
            type: "body",
            parameters: [
              { type: "text", text: record.goat_id },
              { type: "text", text: record.item_name },
              { type: "text", text: record.dose || "Not specified" },
              { type: "text", text: dateForTemplate(record.next_due_date) },
              { type: "text", text: offsetDays === 0 ? "Due today" : "Due in 3 days" },
            ],
          }],
        },
      }),
    },
  );

  const result = await response.json();
  if (!response.ok) {
    throw new Error(result.error?.message || `WhatsApp API returned ${response.status}`);
  }
  const messageId = result.messages?.[0]?.id;
  if (typeof messageId !== "string" || !messageId) {
    throw new Error("WhatsApp API returned success without a message ID");
  }
  return messageId;
}

Deno.serve(async (request) => {
  if (request.method !== "POST") {
    return new Response("Method not allowed", { status: 405 });
  }
  if (!cronSecret || request.headers.get("x-cron-secret") !== cronSecret) {
    return new Response("Unauthorized", { status: 401 });
  }

  const required = {
    SUPABASE_URL: supabaseUrl,
    SUPABASE_SERVICE_ROLE_KEY: serviceRoleKey,
    WHATSAPP_PHONE_NUMBER_ID: phoneNumberId,
    WHATSAPP_ACCESS_TOKEN: accessToken,
    WHATSAPP_TEMPLATE_NAME: templateName,
    WHATSAPP_TEMPLATE_LANGUAGE: templateLanguage,
    WHATSAPP_GRAPH_API_VERSION: graphApiVersion,
  };
  const missing = Object.entries(required).filter(([, value]) => !value).map(([name]) => name);
  if (missing.length) {
    return Response.json({ error: `Missing function secrets: ${missing.join(", ")}` }, { status: 500 });
  }

  const supabase = createClient(supabaseUrl!, serviceRoleKey!, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const today = localDateInIndia(new Date());
  const settingsResult = await supabase
    .from("medicine_whatsapp_settings")
    .select("farm_id, recipient_phone")
    .eq("enabled", true);
  if (settingsResult.error) {
    return Response.json({ error: settingsResult.error.message }, { status: 500 });
  }

  let sent = 0;
  let skipped = 0;
  const errors: string[] = [];

  for (const setting of settingsResult.data as ReminderSetting[]) {
    const activeGoatsResult = await supabase
      .from("goats")
      .select("goat_id")
      .eq("farm_id", setting.farm_id)
      .eq("status", "Active");
    if (activeGoatsResult.error) {
      errors.push(`${setting.farm_id}: ${activeGoatsResult.error.message}`);
      continue;
    }
    const activeGoatIds = new Set((activeGoatsResult.data || []).map((goat) => goat.goat_id));
    if (!activeGoatIds.size) continue;

    for (const offsetDays of [3, 0]) {
      const dueDate = addDays(today, offsetDays);
      const recordsResult = await supabase
        .from("health_records")
        .select("id, farm_id, goat_id, record_type, item_name, dose, next_due_date")
        .eq("farm_id", setting.farm_id)
        .eq("next_due_date", dueDate);
      if (recordsResult.error) {
        errors.push(`${setting.farm_id}: ${recordsResult.error.message}`);
        continue;
      }

      for (const record of recordsResult.data as HealthRecord[]) {
        if (!activeGoatIds.has(record.goat_id)) continue;
        const claimResult = await supabase.rpc("claim_medicine_reminder", {
          p_farm_id: record.farm_id,
          p_health_record_id: record.id,
          p_due_date: record.next_due_date,
          p_reminder_offset_days: offsetDays,
        });
        if (claimResult.error) {
          errors.push(`${record.goat_id}/${record.item_name}: ${claimResult.error.message}`);
          continue;
        }
        if (!claimResult.data) {
          skipped++;
          continue;
        }

        try {
          const providerMessageId = await sendWhatsAppMessage(
            setting.recipient_phone,
            record,
            offsetDays,
          );
          const updateResult = await supabase
            .from("medicine_reminder_deliveries")
            .update({
              status: "sent",
              sent_at: new Date().toISOString(),
              provider_message_id: providerMessageId,
              last_error: null,
            })
            .eq("health_record_id", record.id)
            .eq("due_date", record.next_due_date)
            .eq("reminder_offset_days", offsetDays);
          if (updateResult.error) throw updateResult.error;
          sent++;
        } catch (error) {
          const message = error instanceof Error ? error.message : String(error);
          const updateResult = await supabase
            .from("medicine_reminder_deliveries")
            .update({ status: "failed", last_error: message.slice(0, 1000) })
            .eq("health_record_id", record.id)
            .eq("due_date", record.next_due_date)
            .eq("reminder_offset_days", offsetDays);
          if (updateResult.error) {
            errors.push(`${record.goat_id}/${record.item_name}: ${message}; ${updateResult.error.message}`);
          } else {
            errors.push(`${record.goat_id}/${record.item_name}: ${message}`);
          }
        }
      }
    }
  }

  return Response.json({ date: today, sent, skipped, errors }, {
    status: errors.length ? 207 : 200,
  });
});
