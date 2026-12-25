using System.Security.Claims;
using Npgsql;
using Splitty.DTO.Response;
using Splitty.Repository;
using Splitty.Service;

namespace Splitty.API.Middleware;

public class GlobalExceptionHandlingMiddleware(
    RequestDelegate next,
    IHostEnvironment environment,
    ILogger<GlobalExceptionHandlingMiddleware> logger)
{
    public async Task InvokeAsync(HttpContext context)
    {
        try
        {
            await next(context);
        }
        catch (RefusalException ex)
        {
            await WriteAsync(context, ex.StatusCode, ex.Message, ex, ex.Code, ex.Expense, ex.Cap);
        }
        catch (RequestRefusedException ex)
        {
            await WriteAsync(context, 400, ex.Message, ex);
        }
        catch (KeyNotFoundException ex)
        {
            await WriteAsync(context, 404, ex.Message, ex);
        }
        catch (ArgumentException ex)
        {
            await WriteAsync(context, 400, ex.Message, ex);
        }
        catch (UnauthorizedAccessException ex)
        {
            await WriteAsync(context, 403, ex.Message, ex);
        }
        catch (Exception ex)
        {
            // The mapped exceptions above are refusals the service meant to make; only these are
            // faults, so only these are logged. A client may send the request again after either
            // status, so a refusal must never end up here.
            logger.LogError(ex, "Unhandled exception on {Method} {Path} for user {UserId} ({TraceId})",
                context.Request.Method,
                context.Request.Path.Value,
                context.User.FindFirstValue(ClaimTypes.NameIdentifier),
                context.TraceIdentifier);

            if (ex is GoogleUnavailableException or RefreshOvertakenException || IsDatabaseUnavailable(ex))
            {
                await WriteAsync(context, 503, "The service is temporarily unavailable. Try again later.", ex);
            }
            else
            {
                await WriteAsync(context, 500, "An error occurred while processing your request.", ex);
            }
        }
    }

    /// <summary>
    /// Whether the database could not be reached, or failed in a way a retry can fix. Entity
    /// Framework wraps these, in an <see cref="InvalidOperationException"/> among others.
    /// </summary>
    private static bool IsDatabaseUnavailable(Exception? ex)
    {
        for (; ex is not null; ex = ex.InnerException)
        {
            if (ex is NpgsqlException { IsTransient: true }) return true;
        }

        return false;
    }

    private async Task WriteAsync(
        HttpContext context,
        int statusCode,
        string message,
        Exception ex,
        ErrorCode? code = null,
        ExpenseResponse? expense = null,
        decimal? cap = null)
    {
        context.Response.StatusCode = statusCode;
        context.Response.ContentType = "application/json";

        await context.Response.WriteAsJsonAsync(new ErrorResponse
        {
            StatusCode = statusCode,
            Message = message,
            // Stack traces leak internals; development only.
            Details = environment.IsDevelopment() ? ex.StackTrace : null,
            TraceId = context.TraceIdentifier,
            Code = code,
            Expense = expense,
            Cap = cap
        });
    }
}
