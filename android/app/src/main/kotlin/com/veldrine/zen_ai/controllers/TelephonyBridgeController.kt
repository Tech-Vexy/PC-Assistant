package com.veldrine.zen_ai.controllers

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.telephony.TelephonyManager
import com.veldrine.zen_ai.NetworkInfoDto
import com.veldrine.zen_ai.SmsMessageDto
import com.veldrine.zen_ai.SmsQueryResultDto
import com.veldrine.zen_ai.TelephonyActionResultDto
import com.veldrine.zen_ai.TelephonyHostApi

/**
 * Controller handling native Android telephony operations (SMS, calls, network details)
 * via type-safe Pigeon host API contracts.
 */
class TelephonyBridgeController(private val context: Context) : TelephonyHostApi {

    override fun isTelephonyAvailable(): Boolean {
        val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
        return tm != null && tm.phoneType != TelephonyManager.PHONE_TYPE_NONE
    }

    override fun sendSms(phoneNumber: String, message: String): TelephonyActionResultDto {
        if (phoneNumber.isBlank() || message.isBlank()) {
            return TelephonyActionResultDto(
                status = "error",
                phoneNumber = phoneNumber,
                error = "phoneNumber and message are required"
            )
        }
        return try {
            val smsManager = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                context.getSystemService(android.telephony.SmsManager::class.java)
            } else {
                @Suppress("DEPRECATION")
                android.telephony.SmsManager.getDefault()
            }
            val parts = smsManager.divideMessage(message)
            if (parts.size > 1) {
                smsManager.sendMultipartTextMessage(phoneNumber, null, parts, null, null)
            } else {
                smsManager.sendTextMessage(phoneNumber, null, message, null, null)
            }
            TelephonyActionResultDto(
                status = "sent",
                phoneNumber = phoneNumber,
                message = message
            )
        } catch (e: Exception) {
            TelephonyActionResultDto(
                status = "error",
                phoneNumber = phoneNumber,
                error = e.message ?: "Failed to send SMS"
            )
        }
    }

    override fun getSmsMessages(limit: Long): SmsQueryResultDto {
        return try {
            val messages = mutableListOf<SmsMessageDto?>()
            val cursor = context.contentResolver.query(
                android.provider.Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf("_id", "address", "body", "date", "type"),
                null,
                null,
                "date DESC"
            )
            cursor?.use { c ->
                val idIdx = c.getColumnIndex("_id")
                val addrIdx = c.getColumnIndex("address")
                val bodyIdx = c.getColumnIndex("body")
                val dateIdx = c.getColumnIndex("date")
                val typeIdx = c.getColumnIndex("type")
                var count = 0
                while (c.moveToNext() && count < limit) {
                    messages.add(
                        SmsMessageDto(
                            id = if (idIdx >= 0) c.getLong(idIdx) else 0L,
                            address = if (addrIdx >= 0) (c.getString(addrIdx) ?: "") else "",
                            body = if (bodyIdx >= 0) (c.getString(bodyIdx) ?: "") else "",
                            date = if (dateIdx >= 0) c.getLong(dateIdx) else 0L,
                            type = if (typeIdx >= 0) c.getLong(typeIdx) else 1L
                        )
                    )
                    count++
                }
            }
            SmsQueryResultDto(
                status = "done",
                count = messages.size.toLong(),
                messages = messages
            )
        } catch (e: Exception) {
            SmsQueryResultDto(
                status = "error",
                count = 0L,
                messages = emptyList(),
                error = e.message ?: "Failed to query SMS"
            )
        }
    }

    override fun makeCall(phoneNumber: String): TelephonyActionResultDto {
        if (phoneNumber.isBlank()) {
            return TelephonyActionResultDto(
                status = "error",
                error = "phoneNumber is required"
            )
        }
        return try {
            val hasCallPerm = context.checkSelfPermission(android.Manifest.permission.CALL_PHONE) ==
                android.content.pm.PackageManager.PERMISSION_GRANTED
            val intent = Intent(
                if (hasCallPerm) Intent.ACTION_CALL else Intent.ACTION_DIAL,
                Uri.parse("tel:$phoneNumber")
            ).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK
            }
            context.startActivity(intent)
            TelephonyActionResultDto(
                status = "calling",
                phoneNumber = phoneNumber
            )
        } catch (e: Exception) {
            TelephonyActionResultDto(
                status = "error",
                phoneNumber = phoneNumber,
                error = e.message ?: "Failed to make call"
            )
        }
    }

    override fun getNetworkInfo(): NetworkInfoDto {
        return try {
            val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager
            val networkOperator = tm?.networkOperatorName ?: "unknown"
            NetworkInfoDto(
                status = "done",
                networkType = "mobile",
                carrier = networkOperator,
                platform = "android"
            )
        } catch (e: Exception) {
            NetworkInfoDto(
                status = "error",
                networkType = "unknown",
                carrier = "unknown",
                platform = "android",
                error = e.message ?: "Unknown error"
            )
        }
    }
}
